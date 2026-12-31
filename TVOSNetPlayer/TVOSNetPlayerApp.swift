import Foundation
import SwiftUI
import TVOSNetPlayerCore

@main
struct TVOSNetPlayerApp: App {
    private let launch: NativeNavigationProbeLaunch

    init() {
        launch = NativeNavigationProbeLaunch.parse(
            arguments: ProcessInfo.processInfo.arguments,
            isSimulator: Self.isSimulatorBuild
        )
    }

    var body: some Scene {
        WindowGroup {
            switch launch {
            case .production:
                ProductionAppRoot()
            case let .diagnostic(configuration):
                NativeNavigationProbeRoot(configuration: configuration)
            case let .invalid(message):
                NativeNavigationProbeLaunchError(message: message)
            }
        }
    }

    private static var isSimulatorBuild: Bool {
        #if targetEnvironment(simulator)
            true
        #else
            false
        #endif
    }
}

private struct ProductionAppRoot: View {
    @StateObject private var model: PlayerViewModel
    @StateObject private var cacheModel: CacheLibraryViewModel
    @StateObject private var discoveryModel: CacheServerDiscoveryViewModel
    @StateObject private var bilibiliModel: BilibiliTaskViewModel
    @StateObject private var resumptionStore: ClientResumptionStore
    @StateObject private var bilibiliLoginModel: BilibiliLoginViewModel

    init() {
        let isUITesting = Self.isUITesting
        let preserveUITestingPreferences = Self.preserveUITestingPreferences
        let defaults = Self.makeDefaults(
            isUITesting: isUITesting,
            preservePreferences: preserveUITestingPreferences
        )
        let resumptionStore = ClientResumptionStore(defaults: defaults)
        let defaultServerAddressText: String?
        if isUITesting && !preserveUITestingPreferences {
            defaultServerAddressText = ""
        } else if defaults.object(forKey: CacheLibraryViewModel.serverAddressDefaultsKey) == nil {
            defaultServerAddressText = resumptionStore.record?.task.endpoint.displayAddress
        } else {
            defaultServerAddressText = nil
        }

        _resumptionStore = StateObject(wrappedValue: resumptionStore)
        _model = StateObject(
            wrappedValue: PlayerViewModel(
                defaultStreamURLText: isUITesting ? "" : nil,
                defaults: defaults,
                resumptionStore: resumptionStore
            )
        )
        _cacheModel = StateObject(
            wrappedValue: CacheLibraryViewModel(
                defaultServerAddressText: defaultServerAddressText,
                defaults: defaults,
                excludesImportedMedia: true
            )
        )
        _discoveryModel = StateObject(wrappedValue: CacheServerDiscoveryViewModel())
        _bilibiliModel = StateObject(
            wrappedValue: BilibiliTaskViewModel(defaults: defaults, resumptionStore: resumptionStore)
        )
        _bilibiliLoginModel = StateObject(wrappedValue: BilibiliLoginViewModel())
    }

    var body: some View {
        ContentView(
            model: model,
            cacheModel: cacheModel,
            discoveryModel: discoveryModel,
            bilibiliModel: bilibiliModel,
            bilibiliLoginModel: bilibiliLoginModel
        )
    }

    private static var isUITesting: Bool {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains("--ui-testing")
        #else
            false
        #endif
    }

    private static var preserveUITestingPreferences: Bool {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains("--ui-testing-preserve-preferences")
        #else
            false
        #endif
    }

    private static func makeDefaults(isUITesting: Bool, preservePreferences: Bool) -> UserDefaults {
        guard isUITesting else {
            return .standard
        }

        let suiteName = "\(Bundle.main.bundleIdentifier ?? "dev.joey.tvos-net-player.tvos").ui-testing"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("Could not create isolated UI test preferences.")
        }
        if !preservePreferences {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}
