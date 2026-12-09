import AppKit
import Testing
@testable import zspeak

@MainActor
@Suite("App lifecycle")
struct AppLifecycleTests {

    @Test("Aparencia do AppKit e aplicada somente apos didFinishLaunching")
    func testAppearanceIsDeferredUntilApplicationDidFinishLaunching() {
        ZSpeakAppDelegate.onDidFinishLaunching = nil
        defer { ZSpeakAppDelegate.onDidFinishLaunching = nil }

        var appliedAppearance: NSAppearance?
        var activationPolicy: NSApplication.ActivationPolicy?
        let installer = AppAppearanceInstaller { appearance in
            appliedAppearance = appearance
        }
        let dockInstaller = AppDockIconInstaller { policy in
            activationPolicy = policy
            return true
        }
        let delegate = ZSpeakAppDelegate(
            appearanceInstaller: installer,
            dockIconInstaller: dockInstaller
        )

        #expect(appliedAppearance == nil)
        #expect(activationPolicy == nil)

        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification)
        )

        #expect(appliedAppearance?.name == .darkAqua)
        #expect(activationPolicy == .regular)
    }

    @Test("Presenter de configuracoes seleciona pagina, ativa app e mostra janela")
    func testSettingsPresenterShowsRequestedPage() {
        var selectedPage: String?
        var didShowDockIcon = false
        var didActivateApplication = false
        var didShowWindow = false

        let presenter = SettingsWindowPresenter(
            setInitialPage: { page in selectedPage = page },
            showDockIcon: { didShowDockIcon = true },
            activateApplication: { didActivateApplication = true },
            showWindow: { didShowWindow = true }
        )

        presenter.show(.permissions)

        #expect(selectedPage == SettingsPage.permissions.rawValue)
        #expect(didShowDockIcon)
        #expect(didActivateApplication)
        #expect(didShowWindow)
    }

    @Test("Startup manual com permissões OK abre visão geral")
    func testStartupWindowPresenterShowsSettingsOverview() {
        var openedPage: SettingsPage?

        let presenter = StartupWindowPresenter(
            hasPendingPermissions: { false },
            isSilentLoginLaunch: { false },
            showSettings: { page in
                openedPage = page
            }
        )

        let opened = presenter.showInitialWindow()

        #expect(opened == true)
        #expect(openedPage?.rawValue == SettingsPage.overview.rawValue)
    }

    @Test("Startup silencioso no login com permissões OK não abre Settings")
    func testStartupSilentLoginWithGrantedPermissionsDoesNotOpenSettings() {
        var openedPage: SettingsPage?

        let presenter = StartupWindowPresenter(
            hasPendingPermissions: { false },
            isSilentLoginLaunch: { true },
            showSettings: { page in
                openedPage = page
            }
        )

        let opened = presenter.showInitialWindow()

        #expect(opened == false)
        #expect(openedPage == nil)
    }

    @Test("Startup com permissão pendente sempre abre direto em Permissões (mesmo no login)")
    func testStartupPendingPermissionsOpensPermissionsPage() {
        var openedPage: SettingsPage?

        let presenter = StartupWindowPresenter(
            hasPendingPermissions: { true },
            isSilentLoginLaunch: { true },
            showSettings: { page in
                openedPage = page
            }
        )

        let opened = presenter.showInitialWindow()

        #expect(opened == true)
        #expect(openedPage?.rawValue == SettingsPage.permissions.rawValue)
    }
}
