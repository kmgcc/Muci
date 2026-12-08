// Archived from ViewModels/AppSessionHost.swift performInitialSetup (4a step 10): v1 library startup.

        let startupResolution: LibraryStartupResolution
        if lifecycleRecoverySucceeded, let registryStore {
            startupResolution = await LibraryStartupContextResolver(registryStore: registryStore)
                .resolve(allowSuccessorAfterRemoval: successorModeAfterRemoval)
        } else if lifecycleRecoverySucceeded, let initialLibraryContext {
            startupResolution = .context(initialLibraryContext)
        } else if lifecycleRecoverySucceeded {
            startupResolution = .noActive
        } else {
            startupResolution = .unavailable
        }
        switch startupResolution {
        case .context(let startupContext):
            do {
                guard let libraryOpenService else { throw LibraryOpenError.libraryNotRegistered }
                _ = try await libraryOpenService.open(selectedURL: startupContext.rootURL, expectedContext: startupContext)
                await restorePlaybackMemoryIfNeeded()
            } catch {
                libraryStartupFailureMessage = LibraryOpenFailure.message(for: error)
                Log.error(
                    "[LibrarySession] initial load failed library=\(startupContext.id): \(error)",
                    category: .library
                )
                await releaseActiveSessionBindings()
                if persistedLibraryRecoveryState == nil,
                   LibraryStartupFailurePolicy.permitsFactoryDefaultFallback(after: error) {
                    if let defaultContext = await ensureFactoryDefaultLibraryIfNeeded(
                        allowUnreachableActiveLibrary: true
                    ) {
                        await restorePlaybackMemoryIfNeeded()
                        _ = defaultContext
                    }
                } else {
                    Log.warning(
                        "[LibrarySession] active library activation deferred; default creation suppressed: \(error)",
                        category: .library
                    )
                }
            }
        case .noActive:
            if persistedLibraryRecoveryState != nil {
                Log.info("[LibrarySession] no active library; persisted recovery state defers default creation", category: .library)
            } else if let defaultContext = await ensureFactoryDefaultLibraryIfNeeded(
                defersFirstLibraryToSetup: true
            ) {
                // The default-library path is either opened or created by the
                // lifecycle service. Both paths activate the session before
                // returning, so the normal empty-library UI can render.
                await restorePlaybackMemoryIfNeeded()
                _ = defaultContext
            } else if isAwaitingFirstRunLibrarySetup {
                Log.info("[LibrarySession] no library yet; waiting for first-run setup", category: .library)
            } else {
                Log.info("[LibrarySession] no active library; waiting for chooser", category: .library)
            }
        case .unavailable:
            if lifecycleRecoverySucceeded, persistedLibraryRecoveryState == nil,
               let defaultContext = await ensureFactoryDefaultLibraryIfNeeded(
                allowUnreachableActiveLibrary: true
            ) {
                await restorePlaybackMemoryIfNeeded()
                _ = defaultContext
            } else {
                Log.info("[LibrarySession] active library unavailable; waiting for reconnect", category: .library)
            }
        }

        // Apart from first-run setup, a normal launch must never publish a
        // completed setup with a nil session. This bounded retry also covers a
        // short-lived contention window when a previous instance is still
        // releasing its writer lease.
        if lifecycleRecoverySucceeded,
           persistedLibraryRecoveryState == nil,
           !isAwaitingFirstRunLibrarySetup,
           activeLibraryBinding.activeSession == nil {
            _ = await ensureFactoryDefaultLibraryWithRetries()
        }
        if activeLibraryBinding.activeSession != nil { libraryStartupFailureMessage = nil }

#if DEBUG
        DebugCrashTrigger.scheduleIfRequested()
#endif
        hasCompletedInitialSetup = true
        showPreservedRelocationCopiesIfNeeded()
        scheduleDeferredLaunchPromptsIfNeeded()
        DebugUIHooks.installIfEnabled(appSession: self)
        if AppSettings.shared.automationEndpointEnabled {
            do {
                try await automationIPCServer?.start()
                isAutomationRunning = automationIPCServer?.isRunning == true
            } catch {
                // Automation is an optional control plane. A stale socket or a
                // transient listener failure must not prevent normal playback and
                // library UI startup; the CLI receives a bounded unavailable
                // result until the next App launch.
                isAutomationRunning = false
                Log.error(
                    "[Automation] failed to start IPC server: \(error.localizedDescription)",
                    category: .library
                )
            }
        }
        CacheManager.trimProcessMemory()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            CacheManager.trimProcessMemory()
            try? await Task.sleep(for: .seconds(7))
            CacheManager.trimRoutinePlaybackMemory()
        }
    