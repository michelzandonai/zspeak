using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Media;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Media;
using Microsoft.Win32;
using ZSpeak.Core.Asr;
using ZSpeak.Core.Cloud;
using ZSpeak.Core.Models;
using ZSpeak.Core.Persistence;
using ZSpeak.Core.Text;
using ZSpeak.Platform.Audio;
using ZSpeak.Platform.Security;
using ZSpeak.Platform.Win32;

namespace ZSpeak.App;

public sealed class AppController : INotifyPropertyChanged, IDisposable
{
    private const string StartupRegistryPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private readonly JsonFileStore _store = new();
    private readonly VocabularyStore _vocabularyStore = new();
    private readonly HistoryStore _historyStore = new();
    private readonly CloudAccountStore _cloudAccountStore;
    private readonly CloudSyncClient _cloudClient;
    private readonly CloudSyncManager _cloudSync;
    private readonly AppStateMachine _stateMachine = new();
    private readonly SemaphoreSlim _toggleGate = new(1, 1);
    private readonly StatusOverlay _overlay = new();
    private readonly System.Windows.Threading.DispatcherTimer _warningTimer = new() { Interval = TimeSpan.FromSeconds(5) };
    private CancellationTokenSource? _modelDownload;
    private ParakeetAsrService? _asr;
    private WasapiMicrophoneCapture? _capture;
    private GlobalHotkey? _hotkey;
    private GlobalHotkey? _escapeHotkey;
    private AppSettings _settings = new();
    private AppStatus _status = AppStatus.Loading;
    private string _statusMessage = "Preparando o modelo local…";
    private string _cloudErrorMessage = string.Empty;
    private string _cloudFeedbackMessage = string.Empty;
    private bool _cloudBusy;
    private nint _targetWindow;
    private bool _settingsLoaded;

    public AppController()
    {
        var version = Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "1.0.115";
        _cloudAccountStore = new CloudAccountStore(tokenStorage: new DpapiCloudTokenStorage());
        _cloudClient = new CloudSyncClient(appVersion: version);
        _cloudSync = new CloudSyncManager(
            _cloudAccountStore,
            _cloudClient,
            _vocabularyStore,
            _historyStore,
            () => _settings,
            ApplyRemoteSettingsAsync);

        _warningTimer.Tick += (_, _) =>
        {
            _warningTimer.Stop();
            if (Status == AppStatus.Ready) _overlay.Hide();
        };
        _cloudSync.StateChanged += OnCloudStateChanged;
        _cloudSync.DataChanged += OnCloudDataChanged;
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    public ObservableCollection<MicrophoneDevice> Microphones { get; } = new();
    public ObservableCollection<TranscriptionRecord> History { get; } = new();
    public ObservableCollection<VocabularyEntry> Vocabulary { get; } = new();
    public ObservableCollection<CloudSessionInfo> CloudSessions { get; } = new();

    public AppStatus Status
    {
        get => _status;
        private set
        {
            _stateMachine.TransitionTo(value);
            _status = value;
            NotifyState();
        }
    }

    public string StatusMessage
    {
        get => _statusMessage;
        private set { _statusMessage = value; OnPropertyChanged(); }
    }

    public string StatusTitle => Status switch
    {
        AppStatus.Loading => "Preparando o zspeak",
        AppStatus.Ready when SelectedMicrophone is null => "Conecte um microfone",
        AppStatus.Ready => "Pronto para transcrever",
        AppStatus.Recording => "Gravando áudio",
        AppStatus.Transcribing => "Transcrevendo localmente",
        _ => "Atenção necessária"
    };

    public string StatusChip => Status switch
    {
        AppStatus.Loading => "CARREGANDO",
        AppStatus.Ready when SelectedMicrophone is null => "SEM MICROFONE",
        AppStatus.Ready => "PRONTO",
        AppStatus.Recording => "AO VIVO",
        AppStatus.Transcribing => "PROCESSANDO",
        _ => "ERRO"
    };

    public string StatusSymbol => Status switch
    {
        AppStatus.Ready when SelectedMicrophone is not null => "\uE73E",
        AppStatus.Recording => "\uE720",
        AppStatus.Loading or AppStatus.Transcribing => "\uE895",
        _ => "\uE7BA"
    };

    public Visibility RetryVisibility => Status == AppStatus.Error || (Status == AppStatus.Ready && SelectedMicrophone is null)
        ? Visibility.Visible : Visibility.Collapsed;

    public System.Windows.Media.Brush StatusBrush => Status switch
    {
        AppStatus.Ready when SelectedMicrophone is null => new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 168, 61)),
        AppStatus.Ready => new SolidColorBrush(System.Windows.Media.Color.FromRgb(84, 209, 158)),
        AppStatus.Recording or AppStatus.Error => new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 77, 82)),
        AppStatus.Transcribing => new SolidColorBrush(System.Windows.Media.Color.FromRgb(89, 199, 237)),
        _ => new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 168, 61))
    };

    public bool CanSelectMicrophone => Status is AppStatus.Ready or AppStatus.Error;
    public int HistoryCount => History.Count;
    public int TodayCount => History.Count(item => item.CreatedAt.LocalDateTime.Date == DateTime.Today);
    public string TotalAudioText => FormatDuration(History.Sum(item => item.AudioSeconds));
    public string AverageRtfText => History.Count == 0 ? "—" : History.Average(item => item.RealTimeFactor).ToString("F2");
    public string AverageInferenceText => History.Count == 0 ? "—" : $"{History.Average(item => item.InferenceSeconds):F1}s";
    public Visibility HasHistoryVisibility => History.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
    public Visibility VocabularyEmptyVisibility => Vocabulary.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    public string LatestTranscriptionText => History.FirstOrDefault()?.Text ?? string.Empty;
    public string LatestTranscriptionMeta => History.FirstOrDefault() is { } item
        ? $"{item.CreatedAt.LocalDateTime:dd/MM/yyyy · HH:mm} · {item.AudioSeconds:F1}s de áudio · RTF {item.RealTimeFactor:F2}"
        : string.Empty;
    public string MicrophoneSummary => SelectedMicrophone?.Name ?? "Não encontrado";
    public string VersionText => $"Versão {Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "1.0.115"}";
    public string HistoryRetentionSummary => $"{_settings.HistoryRetentionLimit:N0} textos · {_settings.AudioRetentionLimit:N0} áudios";
    public string AudioRetentionDescription => _settings.SaveHistoryAudio
        ? $"Mantém até {_settings.AudioRetentionLimit:N0} áudios recentes neste computador para transcrever novamente."
        : "As próximas gravações serão salvas apenas como texto.";

    // Estado de Conta e Cloud Sync
    public string CloudBaseUrl
    {
        get => _cloudSync.BaseUrl;
        set
        {
            if (string.Equals(_cloudSync.BaseUrl, value, StringComparison.Ordinal)) return;
            _cloudSync.BaseUrl = value;
            OnPropertyChanged();
        }
    }

    public bool IsCloudAuthenticated => _cloudSync.IsAuthenticated;
    public bool IsCloudSessionExpired => _cloudSync.SessionExpired;
    public bool IsCloudSyncing => _cloudSync.IsSyncing || _cloudBusy;
    public bool CanTriggerCloudSync => _cloudSync.IsAuthenticated && !_cloudSync.IsSyncing && !_cloudBusy;
    public bool CanSubmitCloudAuth => !_cloudBusy;
    public string CloudUserName => _cloudSync.User?.Name ?? string.Empty;
    public string CloudUserEmail => _cloudSync.User?.Email ?? string.Empty;

    public string CloudSyncStatusText
    {
        get
        {
            if (_cloudSync.IsSyncing) return "Sincronizando…";
            if (_cloudSync.SessionExpired) return "Sessão expirada — entre novamente";
            if (!_cloudSync.IsAuthenticated) return "Desconectado";
            var parsed = CloudTimestamp.ParseOrNull(_cloudSync.LastSyncAt);
            return parsed is { } dt
                ? $"Última sincronização em {dt.LocalDateTime:dd/MM/yyyy · HH:mm}"
                : "Sincronização pendente";
        }
    }

    public string CloudErrorMessage => !string.IsNullOrWhiteSpace(_cloudErrorMessage)
        ? _cloudErrorMessage
        : (_cloudSync.ErrorMessage ?? string.Empty);
    public string CloudFeedbackMessage => _cloudFeedbackMessage;
    public Visibility CloudAuthenticatedVisibility => IsCloudAuthenticated ? Visibility.Visible : Visibility.Collapsed;
    public Visibility CloudUnauthenticatedVisibility => IsCloudAuthenticated ? Visibility.Collapsed : Visibility.Visible;
    public Visibility CloudSessionExpiredVisibility => IsCloudSessionExpired ? Visibility.Visible : Visibility.Collapsed;
    public Visibility CloudErrorVisibility => string.IsNullOrWhiteSpace(CloudErrorMessage) ? Visibility.Collapsed : Visibility.Visible;
    public Visibility CloudFeedbackVisibility => string.IsNullOrWhiteSpace(CloudFeedbackMessage) ? Visibility.Collapsed : Visibility.Visible;
    public Visibility CloudSessionsVisibility => CloudSessions.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    public string HistoryScopeSubtitle => IsCloudAuthenticated
        ? "O histórico de textos é sincronizado com a conta. Os áudios ficam neste computador."
        : "O histórico está neste computador. Ao entrar na conta, você pode sincronizar os textos.";
    public string OverviewHistorySubtitle => IsCloudAuthenticated ? "Conta conectada" : "Sem sincronização";
    public string OverviewPrivacySummary => IsCloudAuthenticated
        ? "Áudio local · textos sincronizados"
        : "Áudio local · sincronização inativa";
    public string LogoutWarning
    {
        get
        {
            var pending = _historyStore.DirtyIds.Count + _vocabularyStore.DirtyIds.Count;
            var notice = pending > 0 || _cloudAccountStore.PreferencesDirty
                ? "Há alterações pendentes. Elas ficam reservadas para esta conta até você entrar novamente.\n\n"
                : string.Empty;
            return notice + "O histórico de textos e o vocabulário desta conta deixarão de aparecer neste PC. "
                + "Os arquivos de áudio locais serão mantidos. Deseja sair?";
        }
    }

    public MicrophoneDevice? SelectedMicrophone
    {
        get => (_settings.UseSystemMicrophone ? Microphones.FirstOrDefault(item => item.IsDefault) : null)
            ?? Microphones.FirstOrDefault(microphone => microphone.Id == _settings.MicrophoneId)
            ?? Microphones.FirstOrDefault();
        set
        {
            if (value is null || value.Id == _settings.MicrophoneId)
            {
                return;
            }

            UpdateSettings(_settings with { MicrophoneId = value.Id, UseSystemMicrophone = false });
            OnPropertyChanged();
            OnPropertyChanged(nameof(UseSystemMicrophone));
            OnPropertyChanged(nameof(MicrophoneSummary));
        }
    }

    public bool UseSystemMicrophone
    {
        get => _settings.UseSystemMicrophone;
        set
        {
            if (value == _settings.UseSystemMicrophone) return;
            UpdateSettings(_settings with { UseSystemMicrophone = value });
            OnPropertyChanged();
            OnPropertyChanged(nameof(SelectedMicrophone));
            OnPropertyChanged(nameof(MicrophoneSummary));
        }
    }

    public bool AutoPaste
    {
        get => _settings.AutoPaste;
        set
        {
            if (value == _settings.AutoPaste) return;
            UpdateSettings(_settings with { AutoPaste = value }, syncPreference: true);
            OnPropertyChanged();
            OnPropertyChanged(nameof(InsertionMode));
        }
    }

    public string InsertionMode
    {
        get => _settings.AutoPaste ? "paste" : "copy";
        set
        {
            var autoPaste = !string.Equals(value, "copy", StringComparison.Ordinal);
            if (autoPaste == _settings.AutoPaste) return;
            UpdateSettings(_settings with { AutoPaste = autoPaste }, syncPreference: true);
            OnPropertyChanged();
            OnPropertyChanged(nameof(AutoPaste));
        }
    }

    public bool ShowOverlay { get => _settings.ShowOverlay; set => SetSetting(value, _settings.ShowOverlay, s => s with { ShowOverlay = value }); }
    public bool SoundFeedback { get => _settings.SoundFeedback; set => SetSetting(value, _settings.SoundFeedback, s => s with { SoundFeedback = value }, syncPreference: true); }
    public bool ShowLatency { get => _settings.ShowLatency; set => SetSetting(value, _settings.ShowLatency, s => s with { ShowLatency = value }, syncPreference: true); }
    public bool EscapeCancelsRecording { get => _settings.EscapeCancelsRecording; set => SetSetting(value, _settings.EscapeCancelsRecording, s => s with { EscapeCancelsRecording = value }); }
    public bool SaveHistoryAudio
    {
        get => _settings.SaveHistoryAudio;
        set
        {
            SetSetting(value, _settings.SaveHistoryAudio, s => s with { SaveHistoryAudio = value });
            OnPropertyChanged(nameof(AudioRetentionDescription));
        }
    }

    public bool LaunchAtStartup
    {
        get => _settings.LaunchAtStartup;
        set
        {
            if (value == _settings.LaunchAtStartup) return;
            ConfigureStartup(value);
            UpdateSettings(_settings with { LaunchAtStartup = value });
            OnPropertyChanged();
        }
    }

    public async Task InitializeAsync()
    {
        DisposeRuntime();
        Status = AppStatus.Loading;
        StatusMessage = "Preparando o modelo local…";
        _settings = await _store.LoadSettingsAsync();
        if (_settings.SchemaVersion < 2)
        {
            _settings = _settings with { SchemaVersion = 2 };
            await _store.SaveSettingsAsync(_settings);
        }

        _historyStore.MaxTextRecords = _settings.HistoryRetentionLimit;
        _historyStore.MaxAudioFiles = _settings.AudioRetentionLimit;
        _settingsLoaded = true;

        var enumeratedDevices = await Task.Run(WasapiMicrophoneCapture.EnumerateDevices);
        Microphones.Clear();
        foreach (var microphone in enumeratedDevices)
        {
            Microphones.Add(microphone);
        }

        if (_settings.MicrophoneId is null && Microphones.FirstOrDefault() is { } defaultMicrophone)
        {
            _settings = _settings with { MicrophoneId = defaultMicrophone.Id };
            await _store.SaveSettingsAsync(_settings);
        }

        await _historyStore.LoadAsync();
        await _vocabularyStore.LoadAsync(seedDefaults: true);
        RefreshHistoryCollection();
        RefreshVocabularyCollection();
        NotifySettings();
        NotifyCloud();

        if (_cloudSync.IsAuthenticated)
        {
            _cloudSync.StartPeriodicSync();
            _ = Task.Run(async () =>
            {
                await _cloudSync.SyncNowAsync(userInitiated: false);
                await _cloudSync.RefreshSessionsAsync();
            });
        }
        else
        {
            _ = _cloudSync.RefreshAuthConfigAsync();
        }

        _hotkey = new GlobalHotkey(_settings.HotkeyModifiers, _settings.HotkeyVirtualKey);
        _hotkey.Pressed += OnHotkeyPressed;
        _modelDownload = new CancellationTokenSource();
        var progress = new Progress<ModelDownloadProgress>(value =>
        {
            StatusMessage = value.Percentage is { } percentage
                ? $"Baixando Parakeet V3: {percentage:F1}%"
                : $"Baixando Parakeet V3: {value.BytesReceived / 1024d / 1024d:F1} MiB";
        });
        var model = await new ParakeetModelManager().EnsureAsync(progress: progress, cancellationToken: _modelDownload.Token);
        StatusMessage = "Carregando Parakeet V3 na CPU…";
        _asr = await Task.Run(() => new ParakeetAsrService(model), _modelDownload.Token);
        Status = AppStatus.Ready;
        StatusMessage = Microphones.Count == 0
            ? "O modelo está pronto. Conecte o microfone e tente novamente."
            : "Pronto — Ctrl+Alt+Espaço inicia a gravação.";
    }

    public async Task ToggleRecordingAsync()
    {
        if (!await _toggleGate.WaitAsync(0)) return;
        try
        {
            if (Status == AppStatus.Ready) await StartRecordingAsync();
            else if (Status == AppStatus.Recording) await StopAndTranscribeAsync();
        }
        catch (Exception exception) { SetFatalError(exception.Message); }
        finally { _toggleGate.Release(); }
    }

    private async Task StartRecordingAsync()
    {
        if (_asr is null) throw new InvalidOperationException("O modelo local ainda não está pronto.");
        var selectedMicrophone = SelectedMicrophone;
        if (selectedMicrophone is null) throw new InvalidOperationException("Nenhum microfone ativo foi encontrado.");

        _warningTimer.Stop();
        _targetWindow = TextInserter.CaptureForegroundWindow();
        var capture = new WasapiMicrophoneCapture();
        capture.LevelChanged += OnCaptureLevelChanged;
        try
        {
            await Task.Run(() => capture.Start(selectedMicrophone.Id));
            _capture = capture;
        }
        catch
        {
            capture.LevelChanged -= OnCaptureLevelChanged;
            capture.Dispose();
            _capture = null;
            throw;
        }
        if (_settings.EscapeCancelsRecording)
        {
            try
            {
                _escapeHotkey = new GlobalHotkey(0, 0x1B);
                _escapeHotkey.Pressed += OnEscapePressed;
            }
            catch
            {
                // Outro aplicativo pode reservar Escape; a gravação principal continua funcional.
                _escapeHotkey = null;
            }
        }
        if (_settings.SoundFeedback) SystemSounds.Asterisk.Play();
        Status = AppStatus.Recording;
        StatusMessage = "Gravando — pressione Ctrl+Alt+Espaço para encerrar.";
        if (_settings.ShowOverlay) _overlay.ShowRecording(TextInserter.GetWindowTitle(_targetWindow), selectedMicrophone.Name);
    }

    private async Task StopAndTranscribeAsync()
    {
        DisposeEscapeHotkey();
        Status = AppStatus.Transcribing;
        StatusMessage = "Transcrevendo localmente…";
        if (_settings.ShowOverlay) _overlay.ShowTranscribing();
        var capture = _capture ?? throw new InvalidOperationException("A captura não está ativa.");
        _capture = null;
        float[] samples;
        try
        {
            samples = await capture.StopAsync();
        }
        finally
        {
            capture.LevelChanged -= OnCaptureLevelChanged;
            capture.Dispose();
        }
        if (_settings.SoundFeedback) SystemSounds.Asterisk.Play();
        if (samples.Length < 1_600)
        {
            Status = AppStatus.Ready;
            StatusMessage = "A gravação foi curta demais para gerar texto.";
            _overlay.Hide();
            return;
        }

        var targetTitle = TextInserter.GetWindowTitle(_targetWindow);
        var targetProcess = TextInserter.GetProcessName(_targetWindow);
        var contexts = FocusedAppContext.CategoriesFor(targetProcess, targetTitle, _settings.CustomDevProcesses);
        var isDevContext = contexts.Contains(VocabularyEntryContext.Dev);

        var result = await Task.Run(() => _asr!.Transcribe(samples));
        if (!string.IsNullOrWhiteSpace(result.Text))
        {
            var withVocab = _vocabularyStore.ApplyReplacements(result.Text, contexts);
            var text = PTBRTextNormalizer.Normalize(
                withVocab,
                capitalizeSentences: !isDevContext,
                protectedLowercaseTerms: _vocabularyStore.GetProtectedLowercaseTerms(contexts));

            var delivery = await TranscriptionDelivery.RunAsync(
                async () =>
                {
                    if (!_settings.AutoPaste)
                    {
                        await TextInserter.CopyAsync(text);
                        return ClipboardDelivery.Copied;
                    }

                    var paste = await TextInserter.CopyAndPasteAsync(text, _targetWindow);
                    return paste.InputSent ? ClipboardDelivery.PasteRequested : ClipboardDelivery.PasteUnavailable;
                },
                () => _historyStore.AddRecordAsync(
                    text: text,
                    audioSeconds: result.AudioDuration.TotalSeconds,
                    inferenceSeconds: result.InferenceDuration.TotalSeconds,
                    samples: samples,
                    saveAudio: _settings.SaveHistoryAudio,
                    targetAppName: targetTitle));
            if (delivery.HistorySaved) RefreshHistoryCollection();
            Status = AppStatus.Ready;
            StatusMessage = DescribeDelivery(delivery);
            if (delivery.NeedsRecovery)
            {
                _overlay.Hide();
                MainWindow.ShowUnsentTranscription(text);
            }
            else if (delivery.HasWarning && _settings.ShowOverlay)
            {
                _overlay.ShowError(StatusMessage);
                _warningTimer.Start();
            }
            else
            {
                _overlay.Hide();
            }
            return;
        }

        StatusMessage = "Nenhuma fala foi reconhecida.";
        Status = AppStatus.Ready;
        _overlay.Hide();
    }

    private static string DescribeDelivery(TranscriptionDeliveryResult result)
    {
        if (result.NeedsRecovery) return "Não foi possível copiar nem salvar. Recupere o texto na janela aberta.";
        if (result.Clipboard == ClipboardDelivery.Failed) return "Não foi possível copiar. O texto foi salvo no Histórico.";
        var message = result.Clipboard switch
        {
            ClipboardDelivery.PasteRequested => "Texto copiado e Ctrl+V enviado ao aplicativo.",
            ClipboardDelivery.PasteUnavailable => "Texto copiado. Use Ctrl+V no aplicativo de destino.",
            _ => "Texto copiado para a área de transferência."
        };
        return result.HistorySaved ? message : message + " Não foi possível salvar no Histórico.";
    }

    public async Task RetranscribeHistoryAsync(TranscriptionRecord record)
    {
        if (_asr is null)
        {
            StatusMessage = "Aguarde o modelo local terminar de carregar.";
            return;
        }

        if (!record.HasAudio)
        {
            StatusMessage = "Este registro não possui áudio WAV salvo neste PC.";
            return;
        }

        if (!await _toggleGate.WaitAsync(0)) return;
        try
        {
            if (Status != AppStatus.Ready) return;
            Status = AppStatus.Transcribing;
            StatusMessage = "Transcrevendo novamente com o vocabulário atual…";
            var isDev = FocusedAppContext.IsDevApp(null, record.TargetAppName, _settings.CustomDevProcesses);
            var contexts = isDev
                ? new HashSet<VocabularyEntryContext> { VocabularyEntryContext.Global, VocabularyEntryContext.Dev }
                : new HashSet<VocabularyEntryContext> { VocabularyEntryContext.Global };

            await _historyStore.RetranscribeAsync(
                record.Id,
                _asr,
                _vocabularyStore,
                activeContexts: contexts,
                capitalizeSentences: !isDev);
            RefreshHistoryCollection();
            Status = AppStatus.Ready;
            StatusMessage = "Texto atualizado com o vocabulário atual.";
        }
        catch (Exception exception)
        {
            Status = AppStatus.Ready;
            StatusMessage = $"Não foi possível transcrever novamente. {exception.Message}";
        }
        finally
        {
            _toggleGate.Release();
        }
    }

    public async Task CorrectInVocabularyAsync(
        string wrongPhrase,
        string correctTerm,
        VocabularyEntryContext context = VocabularyEntryContext.Global,
        Guid? recordId = null)
    {
        var (entry, _) = await _historyStore.CorrectInVocabularyAsync(
            wrongPhrase,
            correctTerm,
            _vocabularyStore,
            context,
            recordId);
        if (entry is null) return;

        RefreshVocabularyCollection();
        RefreshHistoryCollection();
        StatusMessage = $"Vocabulário atualizado: \"{entry.Term}\".";
    }

    public async Task DeleteHistoryAsync(TranscriptionRecord record)
    {
        await _historyStore.DeleteRecordAsync(record.Id);
        RefreshHistoryCollection();
    }

    public async Task ClearHistoryAsync()
    {
        await _historyStore.ClearAsync(deleteAudioFiles: true);
        RefreshHistoryCollection();
    }

    public async Task AddVocabularyAsync(
        string term,
        string? aliasesRaw = null,
        VocabularyEntryContext context = VocabularyEntryContext.Global)
    {
        var aliases = VocabularyStore.ParseAliasesInput(aliasesRaw);
        var entry = await _vocabularyStore.AddOrMergeEntryAsync(term, aliases, context);
        if (entry is null) return;
        RefreshVocabularyCollection();
    }

    public async Task ToggleVocabularyEnabledAsync(VocabularyEntry entry)
    {
        await _vocabularyStore.UpdateEntryAsync(
            entry.Id,
            entry.Term,
            entry.Aliases,
            entry.Context,
            isEnabled: !entry.IsEnabled,
            weight: entry.Weight);
        RefreshVocabularyCollection();
    }

    public async Task RemoveVocabularyAsync(VocabularyEntry entry)
    {
        await _vocabularyStore.DeleteEntryAsync(entry.Id);
        RefreshVocabularyCollection();
    }

    // Ações de Conta e Cloud Sync
    public async Task<bool> LoginCloudAsync(string email, string password)
    {
        _cloudBusy = true;
        _cloudErrorMessage = string.Empty;
        _cloudFeedbackMessage = string.Empty;
        NotifyCloud();
        try
        {
            await _cloudSync.LoginAsync(email, password);
            _cloudSync.StartPeriodicSync();
            await _cloudSync.RefreshSessionsAsync();
            RefreshCloudSessionsCollection();
            RefreshHistoryCollection();
            RefreshVocabularyCollection();
            _cloudFeedbackMessage = _cloudSync.ErrorMessage is null
                ? "Conta conectada e dados sincronizados."
                : string.Empty;
            return _cloudSync.IsAuthenticated;
        }
        catch (Exception ex)
        {
            _cloudErrorMessage = ex.Message;
            return false;
        }
        finally
        {
            _cloudBusy = false;
            NotifyCloud();
        }
    }

    public async Task<bool> RegisterCloudAsync(string name, string email, string password, string? inviteCode)
    {
        _cloudBusy = true;
        _cloudErrorMessage = string.Empty;
        _cloudFeedbackMessage = string.Empty;
        NotifyCloud();
        try
        {
            await _cloudSync.RegisterAsync(name, email, password, inviteCode);
            _cloudSync.StartPeriodicSync();
            await _cloudSync.RefreshSessionsAsync();
            RefreshCloudSessionsCollection();
            RefreshHistoryCollection();
            RefreshVocabularyCollection();
            _cloudFeedbackMessage = _cloudSync.ErrorMessage is null
                ? "Conta criada e dados sincronizados."
                : string.Empty;
            return _cloudSync.IsAuthenticated;
        }
        catch (Exception ex)
        {
            _cloudErrorMessage = ex.Message;
            return false;
        }
        finally
        {
            _cloudBusy = false;
            NotifyCloud();
        }
    }

    public async Task SyncCloudNowAsync()
    {
        _cloudErrorMessage = string.Empty;
        _cloudFeedbackMessage = string.Empty;
        NotifyCloud();

        var ok = await _cloudSync.SyncNowAsync(userInitiated: true);
        if (ok)
        {
            _cloudFeedbackMessage = "Dados sincronizados com a nuvem.";
            await _cloudSync.RefreshSessionsAsync();
        }
        else
        {
            _cloudErrorMessage = _cloudSync.ErrorMessage ?? "Não foi possível sincronizar com a nuvem.";
        }

        RefreshCloudSessionsCollection();
        RefreshHistoryCollection();
        RefreshVocabularyCollection();
        NotifyCloud();
    }

    public async Task LogoutCloudAsync()
    {
        _cloudBusy = true;
        _cloudErrorMessage = string.Empty;
        _cloudFeedbackMessage = string.Empty;
        NotifyCloud();
        try
        {
            await _cloudSync.LogoutAsync();
            RefreshCloudSessionsCollection();
            RefreshHistoryCollection();
            RefreshVocabularyCollection();
            _cloudFeedbackMessage = "Você saiu da conta. Os arquivos de áudio foram mantidos neste PC.";
        }
        catch (Exception)
        {
            _cloudErrorMessage = "Não foi possível concluir a saída com segurança. Verifique o armazenamento deste PC e tente novamente.";
        }
        finally
        {
            _cloudBusy = false;
            NotifyCloud();
        }
    }

    public async Task<bool> ChangeCloudPasswordAsync(string currentPassword, string newPassword, bool revokeOtherSessions)
    {
        _cloudBusy = true;
        _cloudErrorMessage = string.Empty;
        _cloudFeedbackMessage = string.Empty;
        NotifyCloud();
        try
        {
            await _cloudSync.ChangePasswordAsync(currentPassword, newPassword, revokeOtherSessions);
            RefreshCloudSessionsCollection();
            _cloudFeedbackMessage = "Senha alterada com sucesso.";
            return true;
        }
        catch (Exception ex)
        {
            _cloudErrorMessage = ex.Message;
            return false;
        }
        finally
        {
            _cloudBusy = false;
            NotifyCloud();
        }
    }

    public async Task RevokeCloudSessionAsync(CloudSessionInfo session)
    {
        _cloudErrorMessage = string.Empty;
        _cloudFeedbackMessage = string.Empty;
        await _cloudSync.RevokeSessionAsync(session.Id);
        RefreshCloudSessionsCollection();
        NotifyCloud();
    }

    private async Task ApplyRemoteSettingsAsync(AppSettings remoteSettings)
    {
        _settings = remoteSettings;
        _historyStore.MaxTextRecords = _settings.HistoryRetentionLimit;
        _historyStore.MaxAudioFiles = _settings.AudioRetentionLimit;
        await _store.SaveSettingsAsync(_settings);
        await _historyStore.ApplyRetentionLimitsAsync();

        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        if (dispatcher is not null)
        {
            await dispatcher.InvokeAsync(NotifySettings);
        }
    }

    private void OnCloudStateChanged()
    {
        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        if (dispatcher is not null)
        {
            _ = dispatcher.InvokeAsync(() =>
            {
                RefreshCloudSessionsCollection();
                NotifyCloud();
            });
        }
    }

    private void OnCloudDataChanged()
    {
        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        if (dispatcher is not null)
        {
            _ = dispatcher.InvokeAsync(() =>
            {
                RefreshHistoryCollection();
                RefreshVocabularyCollection();
            });
        }
    }

    private void RefreshHistoryCollection()
    {
        History.Clear();
        foreach (var record in _historyStore.Records) History.Add(record);
        NotifyHistory();
    }

    private void RefreshVocabularyCollection()
    {
        Vocabulary.Clear();
        foreach (var entry in _vocabularyStore.Entries) Vocabulary.Add(entry);
        NotifyVocabulary();
    }

    private void RefreshCloudSessionsCollection()
    {
        CloudSessions.Clear();
        foreach (var session in _cloudSync.Sessions) CloudSessions.Add(session);
        OnPropertyChanged(nameof(CloudSessionsVisibility));
    }

    private void SetSetting(
        bool value,
        bool current,
        Func<AppSettings, AppSettings> update,
        bool syncPreference = false,
        [CallerMemberName] string? propertyName = null)
    {
        if (value == current) return;
        UpdateSettings(update(_settings), syncPreference);
        OnPropertyChanged(propertyName);
    }

    private void UpdateSettings(AppSettings settings, bool syncPreference = false)
    {
        _settings = settings;
        if (_settingsLoaded)
        {
            _ = _store.SaveSettingsAsync(_settings);
            if (syncPreference)
            {
                _cloudSync.MarkPreferencesDirty();
            }
        }
    }

    private static void ConfigureStartup(bool enabled)
    {
        using var key = Registry.CurrentUser.OpenSubKey(StartupRegistryPath, writable: true)
            ?? Registry.CurrentUser.CreateSubKey(StartupRegistryPath, writable: true);
        if (enabled)
        {
            var executable = Environment.ProcessPath ?? throw new InvalidOperationException("Executável não encontrado.");
            key.SetValue("zspeak", $"\"{executable}\"");
        }
        else key.DeleteValue("zspeak", throwOnMissingValue: false);
    }

    private static string FormatDuration(double seconds) => seconds switch
    {
        < 60 => $"{seconds:F0}s",
        < 3600 => $"{TimeSpan.FromSeconds(seconds).TotalMinutes:F1} min",
        _ => $"{TimeSpan.FromSeconds(seconds).TotalHours:F1} h"
    };

    private void NotifyState()
    {
        OnPropertyChanged(nameof(Status)); OnPropertyChanged(nameof(StatusTitle)); OnPropertyChanged(nameof(StatusChip));
        OnPropertyChanged(nameof(StatusBrush)); OnPropertyChanged(nameof(CanSelectMicrophone));
        OnPropertyChanged(nameof(StatusSymbol)); OnPropertyChanged(nameof(RetryVisibility));
    }

    private void NotifySettings()
    {
        OnPropertyChanged(nameof(SelectedMicrophone)); OnPropertyChanged(nameof(MicrophoneSummary));
        OnPropertyChanged(nameof(UseSystemMicrophone)); OnPropertyChanged(nameof(AutoPaste)); OnPropertyChanged(nameof(InsertionMode)); OnPropertyChanged(nameof(ShowOverlay));
        OnPropertyChanged(nameof(SoundFeedback)); OnPropertyChanged(nameof(ShowLatency)); OnPropertyChanged(nameof(EscapeCancelsRecording));
        OnPropertyChanged(nameof(SaveHistoryAudio)); OnPropertyChanged(nameof(HistoryRetentionSummary));
        OnPropertyChanged(nameof(AudioRetentionDescription));
        OnPropertyChanged(nameof(LaunchAtStartup));
    }

    private void NotifyHistory()
    {
        OnPropertyChanged(nameof(HistoryCount)); OnPropertyChanged(nameof(TodayCount)); OnPropertyChanged(nameof(TotalAudioText));
        OnPropertyChanged(nameof(AverageRtfText)); OnPropertyChanged(nameof(AverageInferenceText)); OnPropertyChanged(nameof(HasHistoryVisibility));
        OnPropertyChanged(nameof(LatestTranscriptionText)); OnPropertyChanged(nameof(LatestTranscriptionMeta));
    }

    private void NotifyVocabulary() => OnPropertyChanged(nameof(VocabularyEmptyVisibility));

    private void NotifyCloud()
    {
        OnPropertyChanged(nameof(CloudBaseUrl));
        OnPropertyChanged(nameof(IsCloudAuthenticated));
        OnPropertyChanged(nameof(IsCloudSessionExpired));
        OnPropertyChanged(nameof(IsCloudSyncing));
        OnPropertyChanged(nameof(CanTriggerCloudSync));
        OnPropertyChanged(nameof(CanSubmitCloudAuth));
        OnPropertyChanged(nameof(CloudUserName));
        OnPropertyChanged(nameof(CloudUserEmail));
        OnPropertyChanged(nameof(CloudSyncStatusText));
        OnPropertyChanged(nameof(CloudErrorMessage));
        OnPropertyChanged(nameof(CloudFeedbackMessage));
        OnPropertyChanged(nameof(CloudAuthenticatedVisibility));
        OnPropertyChanged(nameof(CloudUnauthenticatedVisibility));
        OnPropertyChanged(nameof(CloudSessionExpiredVisibility));
        OnPropertyChanged(nameof(CloudErrorVisibility));
        OnPropertyChanged(nameof(CloudFeedbackVisibility));
        OnPropertyChanged(nameof(CloudSessionsVisibility));
        OnPropertyChanged(nameof(HistoryScopeSubtitle));
        OnPropertyChanged(nameof(OverviewHistorySubtitle));
        OnPropertyChanged(nameof(OverviewPrivacySummary));
    }

    private void OnCaptureLevelChanged(object? sender, float level) => _overlay.UpdateLevel(level);
    private void OnEscapePressed(object? sender, EventArgs args) => System.Windows.Application.Current.Dispatcher.InvokeAsync(CancelRecordingAsync);
    private void OnHotkeyPressed(object? sender, EventArgs args) => System.Windows.Application.Current.Dispatcher.InvokeAsync(ToggleRecordingAsync);
    public void CancelModelDownload() => _modelDownload?.Cancel();

    public void SetFatalError(string message)
    {
        Status = AppStatus.Error;
        StatusMessage = message;
        if (_settings.ShowOverlay) _overlay.ShowError("Abra o menu do zspeak para tentar novamente");
    }

    private void DisposeRuntime()
    {
        _warningTimer.Stop();
        _overlay.Hide();
        DisposeEscapeHotkey();
        _hotkey?.Dispose(); _hotkey = null;
        _capture?.Dispose(); _capture = null;
        _asr?.Dispose(); _asr = null;
        _modelDownload?.Dispose(); _modelDownload = null;
    }

    private async Task CancelRecordingAsync()
    {
        if (Status != AppStatus.Recording || !await _toggleGate.WaitAsync(0)) return;
        try
        {
            var capture = _capture;
            _capture = null;
            DisposeEscapeHotkey();
            if (capture is not null)
            {
                capture.LevelChanged -= OnCaptureLevelChanged;
                await capture.StopAsync();
                capture.Dispose();
            }
            Status = AppStatus.Ready;
            StatusMessage = "Gravação cancelada. A área de transferência e o histórico continuam iguais.";
            _overlay.Hide();
        }
        catch (Exception exception) { SetFatalError(exception.Message); }
        finally { _toggleGate.Release(); }
    }

    private void DisposeEscapeHotkey()
    {
        if (_escapeHotkey is null) return;
        _escapeHotkey.Pressed -= OnEscapePressed;
        _escapeHotkey.Dispose();
        _escapeHotkey = null;
    }

    public void Dispose()
    {
        _cloudSync.StateChanged -= OnCloudStateChanged;
        _cloudSync.DataChanged -= OnCloudDataChanged;
        _cloudSync.Dispose();
        _cloudClient.Dispose();
        DisposeRuntime();
        _overlay.Close();
        _toggleGate.Dispose();
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}
