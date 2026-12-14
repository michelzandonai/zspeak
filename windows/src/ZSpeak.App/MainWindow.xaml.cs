using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using ZSpeak.Core.Cloud;
using ZSpeak.Core.Models;
using ZSpeak.Platform.Win32;

namespace ZSpeak.App;

public partial class MainWindow : Window
{
    private readonly AppController _controller;
    private readonly Dictionary<string, FrameworkElement> _pages;
    private Guid? _correctionRecordId;

    public MainWindow(AppController controller)
    {
        _controller = controller;
        InitializeComponent();
        DataContext = controller;
        _pages = new Dictionary<string, FrameworkElement>(StringComparer.Ordinal)
        {
            ["Overview"] = OverviewPage,
            ["History"] = HistoryPage,
            ["Benchmark"] = BenchmarkPage,
            ["Vocabulary"] = VocabularyPage,
            ["Account"] = AccountPage,
            ["Correction"] = CorrectionPage,
            ["Keyboard"] = KeyboardPage,
            ["Microphone"] = MicrophonePage,
            ["General"] = GeneralPage,
            ["Permissions"] = PermissionsPage,
            ["About"] = AboutPage
        };
    }

    private void Navigate_Checked(object sender, RoutedEventArgs e)
    {
        if (_pages is null || sender is not System.Windows.Controls.RadioButton { Tag: string page } || !_pages.ContainsKey(page))
        {
            return;
        }

        foreach (var pair in _pages)
        {
            pair.Value.Visibility = pair.Key == page ? Visibility.Visible : Visibility.Collapsed;
        }

        WindowPageTitle.Text = page switch
        {
            "Overview" => "Visão Geral",
            "History" => "Histórico",
            "Benchmark" => "Benchmark",
            "Vocabulary" => "Vocabulário",
            "Account" => "Conta e Nuvem",
            "Correction" => "Correção LLM",
            "Keyboard" => "Atalhos de Teclado",
            "Microphone" => "Microfone",
            "General" => "Geral",
            "Permissions" => "Permissões",
            _ => "Sobre"
        };
    }

    private void TitleBar_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ClickCount == 2)
        {
            WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;
        }
        else
        {
            DragMove();
        }
    }

    private void Minimize_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void Close_Click(object sender, RoutedEventArgs e) => Close();

    private async void RetryInitialization_Click(object sender, RoutedEventArgs e)
    {
        if (_controller.RetryVisibility != Visibility.Visible) return;
        try
        {
            await _controller.InitializeAsync();
        }
        catch (OperationCanceledException)
        {
            _controller.SetFatalError("Download cancelado. Tente novamente quando quiser.");
        }
        catch (Exception exception)
        {
            _controller.SetFatalError(exception.Message);
        }
    }

    private async void CopyHistory_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not System.Windows.Controls.Button { CommandParameter: TranscriptionRecord record }) return;
        try
        {
            await TextInserter.CopyAsync(record.Text);
        }
        catch (Exception)
        {
            System.Windows.MessageBox.Show(this,
                "A área de transferência está ocupada. O texto continua no histórico. Tente copiar novamente.",
                "Não foi possível copiar", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    // Última saída quando nem a área de transferência nem o disco aceitam o
    // texto. A janela não depende das configurações estarem abertas.
    internal static void ShowUnsentTranscription(string text)
    {
        var content = new System.Windows.Controls.StackPanel { Margin = new Thickness(20) };
        var explanation = new TextBlock
        {
            Text = "Não foi possível copiar nem salvar no histórico. Guarde o texto antes de fechar esta janela.",
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 0, 0, 12)
        };
        var transcript = new System.Windows.Controls.TextBox
        {
            Text = text,
            IsReadOnly = true,
            TextWrapping = TextWrapping.Wrap,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Height = 210,
            Margin = new Thickness(0, 0, 0, 12)
        };
        System.Windows.Automation.AutomationProperties.SetName(transcript, "Transcrição para recuperar");
        var copy = new System.Windows.Controls.Button
        {
            Content = "Tentar copiar novamente",
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right
        };
        content.Children.Add(explanation);
        content.Children.Add(transcript);
        content.Children.Add(copy);
        var recovery = new Window
        {
            Title = "Recupere sua transcrição",
            Content = content,
            Width = 540,
            MinWidth = 360,
            SizeToContent = SizeToContent.Height,
            WindowStartupLocation = WindowStartupLocation.CenterScreen
        };
        var copied = false;
        copy.Click += async (_, _) =>
        {
            copy.IsEnabled = false;
            try
            {
                await TextInserter.CopyAsync(text);
                copied = true;
                explanation.Text = "Texto copiado. Cole no aplicativo de destino com Ctrl+V.";
            }
            catch (Exception)
            {
                explanation.Text = "Ainda não foi possível copiar. Selecione o texto e arraste-o até o aplicativo de destino.";
            }
            finally { copy.IsEnabled = true; }
        };
        recovery.Loaded += (_, _) => { transcript.Focus(); transcript.SelectAll(); };
        recovery.Closing += (_, args) =>
        {
            if (!copied)
            {
                args.Cancel = System.Windows.MessageBox.Show(recovery,
                    "Esta é a única cópia disponível no zspeak. Fechar mesmo assim?",
                    "Descartar transcrição?", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No)
                    != MessageBoxResult.Yes;
            }
        };
        recovery.ShowDialog();
    }

    private async void RetranscribeHistory_Click(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.Button { CommandParameter: TranscriptionRecord record })
        {
            await _controller.RetranscribeHistoryAsync(record);
        }
    }

    private void PrepareVocabCorrection_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not System.Windows.Controls.Button { CommandParameter: TranscriptionRecord record })
        {
            return;
        }

        _correctionRecordId = record.Id;
        CorrectionWrongInput.Text = record.Text.Trim();
        CorrectionTermInput.Clear();
        CorrectionContextCombo.SelectedIndex = 0;
        HistoryCorrectionPanel.Visibility = Visibility.Visible;
        CorrectionTermInput.Focus();
    }

    private void CancelVocabCorrection_Click(object sender, RoutedEventArgs e)
    {
        _correctionRecordId = null;
        HistoryCorrectionPanel.Visibility = Visibility.Collapsed;
    }

    private async void SaveVocabCorrection_Click(object sender, RoutedEventArgs e)
    {
        var wrong = CorrectionWrongInput.Text.Trim();
        var correct = CorrectionTermInput.Text.Trim();
        if (correct.Length == 0)
        {
            CorrectionTermInput.Focus();
            return;
        }

        var context = SelectedVocabularyContext(CorrectionContextCombo);
        await _controller.CorrectInVocabularyAsync(wrong, correct, context, _correctionRecordId);
        _correctionRecordId = null;
        CorrectionWrongInput.Clear();
        CorrectionTermInput.Clear();
        HistoryCorrectionPanel.Visibility = Visibility.Collapsed;
    }

    private async void DeleteHistory_Click(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.Button { CommandParameter: TranscriptionRecord record })
        {
            await _controller.DeleteHistoryAsync(record);
        }
    }

    private async void ClearHistory_Click(object sender, RoutedEventArgs e)
    {
        if (_controller.History.Count == 0)
        {
            return;
        }

        var answer = System.Windows.MessageBox.Show(
            this,
            _controller.IsCloudAuthenticated
                ? "Apagar os textos e áudios do histórico? A exclusão dos textos também será sincronizada com a conta."
                : "Apagar os textos e os áudios do histórico deste computador? Esta ação não pode ser desfeita.",
            "Apagar histórico?", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No);
        if (answer == System.Windows.MessageBoxResult.Yes)
        {
            await _controller.ClearHistoryAsync();
        }
    }

    private async void AddVocabulary_Click(object sender, RoutedEventArgs e)
    {
        var term = VocabularyInput.Text.Trim();
        if (term.Length == 0)
        {
            VocabularyInput.Focus();
            return;
        }

        var aliases = VocabularyAliasesInput.Text.Trim();
        var context = SelectedVocabularyContext(VocabularyContextCombo);
        await _controller.AddVocabularyAsync(term, aliases, context);
        VocabularyInput.Clear();
        VocabularyAliasesInput.Clear();
    }

    private async void ToggleVocabularyEnabled_Click(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.CheckBox { Tag: VocabularyEntry entry })
        {
            await _controller.ToggleVocabularyEnabledAsync(entry);
        }
    }

    private async void RemoveVocabulary_Click(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.Button { CommandParameter: VocabularyEntry entry })
        {
            await _controller.RemoveVocabularyAsync(entry);
        }
    }

    private void CloudAuthMode_Changed(object sender, RoutedEventArgs e)
    {
        if (CloudRegisterFields is null || CloudInviteFields is null || CloudSubmitButton is null)
        {
            return;
        }

        var isRegister = CloudRegisterModeRadio.IsChecked == true;
        var registerVisibility = isRegister ? Visibility.Visible : Visibility.Collapsed;
        CloudRegisterFields.Visibility = registerVisibility;
        CloudInviteFields.Visibility = registerVisibility;
        CloudSubmitButton.Content = isRegister ? "Criar conta e sincronizar" : "Entrar e sincronizar";
    }

    private async void CloudAuthSubmit_Click(object sender, RoutedEventArgs e)
    {
        var email = CloudEmailInput.Text.Trim();
        var password = CloudPasswordInput.Password;
        if (email.Length == 0 || password.Length == 0)
        {
            return;
        }

        bool ok;
        if (CloudRegisterModeRadio.IsChecked == true)
        {
            var name = CloudNameInput.Text.Trim();
            var inviteCode = CloudInviteCodeInput.Text.Trim();
            ok = await _controller.RegisterCloudAsync(name, email, password, inviteCode);
        }
        else
        {
            ok = await _controller.LoginCloudAsync(email, password);
        }

        if (ok)
        {
            CloudPasswordInput.Clear();
            CloudInviteCodeInput.Clear();
        }
    }

    private async void CloudSyncNow_Click(object sender, RoutedEventArgs e) =>
        await _controller.SyncCloudNowAsync();

    private async void CloudLogout_Click(object sender, RoutedEventArgs e)
    {
        var answer = System.Windows.MessageBox.Show(
            this, _controller.LogoutWarning,
            "Sair da conta neste PC?",
            MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No);
        if (answer == System.Windows.MessageBoxResult.Yes)
        {
            await _controller.LogoutCloudAsync();
        }
    }

    private async void CloudChangePassword_Click(object sender, RoutedEventArgs e)
    {
        var current = CloudCurrentPasswordInput.Password;
        var next = CloudNewPasswordInput.Password;
        if (current.Length == 0 || next.Length == 0)
        {
            return;
        }

        var revokeOthers = CloudRevokeOthersCheck.IsChecked == true;
        var ok = await _controller.ChangeCloudPasswordAsync(current, next, revokeOthers);
        if (ok)
        {
            CloudCurrentPasswordInput.Clear();
            CloudNewPasswordInput.Clear();
            CloudRevokeOthersCheck.IsChecked = false;
        }
    }

    private async void RevokeSession_Click(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.Button { CommandParameter: CloudSessionInfo session })
        {
            await _controller.RevokeCloudSessionAsync(session);
        }
    }

    private static VocabularyEntryContext SelectedVocabularyContext(System.Windows.Controls.ComboBox combo) =>
        combo.SelectedItem is System.Windows.Controls.ComboBoxItem { Tag: string tag }
        && string.Equals(tag, "dev", StringComparison.OrdinalIgnoreCase)
            ? VocabularyEntryContext.Dev
            : VocabularyEntryContext.Global;

    private static void OpenUri(string uri) =>
        Process.Start(new ProcessStartInfo(uri) { UseShellExecute = true });

    private void OpenMicrophonePrivacy_Click(object sender, RoutedEventArgs e) => OpenUri("ms-settings:privacy-microphone");
    private void OpenGitHub_Click(object sender, RoutedEventArgs e) => OpenUri("https://github.com/michelzandonai/zspeak");
}
