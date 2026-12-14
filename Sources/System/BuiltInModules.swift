// SPDX-License-Identifier: GPL-3.0-or-later
// The app modules TurnOver ships, registered in one place (8 Oct 2026: moved into TurnOverCore from the app, so
// turnover-coretest and the tests see the same modules as TurnOver does).
import Foundation

public enum BuiltInModules {
    public static func register() {
        let h = AppModuleHandler.shared
        h.register(WordAppModule.self, for: WordAppModule.bundleID)
        h.register(DockAppModule.self, for: "com.apple.dock")
        h.register(SpotlightAppModule.self, for: SpotlightAppModule.bundleID)
        h.register(TurnOverSettingsAppModule.self, for: TurnOverSettingsAppModule.bundleID)
        h.register(TerminalAppModule.self, for: TerminalAppModule.bundleID)
        // iTerm2's text is Terminal's shape (a text area described "shell", the same line queries): new output wasn't
        // read and Up said nothing (parts sweep, 14 Oct 2026).
        h.register(TerminalAppModule.self, for: "com.googlecode.iterm2")
        h.register(MailAppModule.self, for: MailAppModule.bundleID)
        h.register(SafariAppModule.self, for: SafariAppModule.bundleID)
        h.register(SystemSettingsAppModule.self, for: SystemSettingsAppModule.bundleID)
        // Previews, off until turned on in the TurnOver menu (Applications).
        h.register(FinderAppModule.self, for: FinderAppModule.bundleID)
        h.register(ClaudeAppModule.self, for: ClaudeTranscript.bundleID)
        h.register(CodexAppModule.self, for: CodexAppModule.bundleID)
        h.register(AppStoreAppModule.self, for: AppStoreAppModule.bundleID)
        h.register(ExcelAppModule.self, for: ExcelAppModule.bundleID)
        h.register(PreviewAppModule.self, for: PreviewAppModule.bundleID)
        h.register(KindleAppModule.self, for: KindleAppModule.bundleID)
        h.register(CalendarAppModule.self, for: CalendarAppModule.bundleID)
        h.register(PagesAppModule.self, for: PagesAppModule.bundleID)
        h.register(PagesAppModule.self, for: PagesAppModule.legacyBundleID)
        h.register(NumbersAppModule.self, for: NumbersAppModule.bundleID)
        h.register(NumbersAppModule.self, for: NumbersAppModule.legacyBundleID)
        h.register(KeynoteAppModule.self, for: KeynoteAppModule.bundleID)
        h.register(KeynoteAppModule.self, for: KeynoteAppModule.legacyBundleID)
        h.register(RemindersAppModule.self, for: RemindersAppModule.bundleID)
        h.register(ContactsAppModule.self, for: ContactsAppModule.bundleID)
        h.register(BooksAppModule.self, for: BooksAppModule.bundleID)
        h.register(CalculatorAppModule.self, for: CalculatorAppModule.bundleID)
        h.register(SpotifyAppModule.self, for: SpotifyAppModule.bundleID)
        h.register(MapsAppModule.self, for: MapsAppModule.bundleID)
        h.register(FaceTimeAppModule.self, for: FaceTimeAppModule.bundleID)
        h.register(ZoomAppModule.self, for: ZoomAppModule.bundleID)
        h.register(FreeformAppModule.self, for: FreeformAppModule.bundleID)
        h.register(ShortcutsAppModule.self, for: ShortcutsAppModule.bundleID)
        h.register(PhotosAppModule.self, for: PhotosAppModule.bundleID)
        registerRecipeApps()
    }

    /// Refresh the recipe layer without changing the registrations for built-in modules.
    public static func registerRecipeApps() {
        var modules: [String: AppModule.Type] = [:]
        for bundle in Recipes.bundles(kind: "media") { modules[bundle] = MediaAppModule.self }
        for bundle in Recipes.bundles(kind: "chat") { modules[bundle] = ChatAppModule.self }
        for bundle in Recipes.bundles(kind: "panes") { modules[bundle] = PanesAppModule.self }
        AppModuleHandler.shared.replaceRecipeModules(modules)
    }
}
