import XCTest

@MainActor
final class HolodeckUITests: XCTestCase {
    private let remote = XCUIRemote.shared

    private func controlCenterButton(in system: XCUIApplication) -> XCUIElement {
        system.buttons.matching(NSPredicate(format: "identifier IN %@", [
            "com.apple.TVSystemUIService.status.controlCenter", // tvOS 27
            "com.apple.status.controlCenterItem" // tvOS 26
        ])).firstMatch
    }

    override func setUpWithError() throws { continueAfterFailure = false }

    /// Opt in with TEST_RUNNER_HOLODECK_PHYSICAL_LAN_TEST=1 and a Mac advertising
    /// its configured library. Approval remains a real action in the Mac's UI.
    func testPhysicalLocalNetworkPairingAndRememberedPlayback() throws {
        guard ProcessInfo.processInfo.environment["HOLODECK_PHYSICAL_LAN_TEST"] == "1" else {
            throw XCTSkip("Requires an awake Apple TV and the Mac's Shader Library approval UI")
        }
        let app = XCUIApplication()
        let suite = "Holodeck.physical-lan-validation"
        app.launchArguments = ["--ui-test-storage-suite", suite, "--ui-test-cleanup-storage-suite"]
        app.launch()
        app.terminate()
        defer {
            app.terminate()
            app.launchArguments = ["--ui-test-storage-suite", suite, "--ui-test-cleanup-storage-suite"]
            app.launch()
            app.terminate()
        }
        app.launchArguments = ["--ui-test-storage-suite", suite, "--ui-test-local-network"]
        app.launch()
        if !app.otherElements["shader-picker"].waitForExistence(timeout: 5) { openPicker(in: app, whilePlaying: false) }
        dismissProfilePickerIfShown()
        let status = app.staticTexts["mac-connection-status"]
        let pairing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Pairing code:"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [pairing], timeout: 45), .completed, app.debugDescription)
        print("Physical TV approval request: \(status.label)")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Physical TV TLS pairing code"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let plasma = card("plasma", in: app)
        XCTAssertTrue(plasma.waitForExistence(timeout: 120), app.debugDescription)
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Now showing"), object: plasma)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 30), .completed)
        XCTAssertTrue(status.label.hasPrefix("Connected to"))
        remote.press(.menu)
        app.terminate()
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 30))
        openPicker(in: app)
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Connected to"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 30), .completed)
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
        if ProcessInfo.processInfo.environment["HOLODECK_PHYSICAL_OFFLINE_TEST"] == "1" {
            print("Physical TV offline check: stop the Mac validation server now")
            let disconnected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Open Holodeck on your Mac"), object: status)
            XCTAssertEqual(XCTWaiter.wait(for: [disconnected], timeout: 90), .completed)
            app.terminate()
            app.launch()
            XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 30))
            openPicker(in: app)
            XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
            XCTAssertFalse(status.label.hasPrefix("Connected to"))
        }
    }

    func testShaderRequestInputCapturesFrameLocksGalleryAndCompletes() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-shader-requests")
        remote.press(.home)
        #if !targetEnvironment(simulator)
        dismissProfilePickerIfShown()
        #endif
        app.launch()
        openPlaybackInput(in: app)
        app.typeText("Make it warmer\n")
        waitForKeyboardToClose(in: app)
        let progress = app.descendants(matching: .any).matching(identifier: "request-progress").firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        remote.press(.select)
        XCTAssertFalse(keyboardDone(in: app).waitForExistence(timeout: 1), "A running request locks new ones")
        remote.press(.menu) // The Gallery is locked, so Back leaves while the Mac keeps working.
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertFalse(app.otherElements["shader-picker"].exists)
        let completion = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Already matches:")).firstMatch
        XCTAssertTrue(completion.waitForExistence(timeout: 30), app.debugDescription)
        openPicker(in: app)
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
    }

    func testShaderRequestClarificationUsesSuggestedAnswerAndKeepsPlayback() {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-shader-requests", "--ui-test-request-clarification"]
        app.launch()
        openPlaybackInput(in: app)
        app.typeText("Make it warmer\n")
        let clarification = app.alerts["One detail needed"]
        XCTAssertTrue(clarification.waitForExistence(timeout: 15), app.debugDescription)
        let focusedSuggestion = clarification.buttons.matching(
            NSPredicate(format: "label == %@ AND hasFocus == YES", "Edit this shader")).firstMatch
        let answerField = clarification.textFields.firstMatch
        let initialFocus = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            answerField.hasFocus || focusedSuggestion.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [initialFocus], timeout: 5), .completed, clarification.debugDescription)
        if !focusedSuggestion.exists { remote.press(.down) }
        XCTAssertTrue(focusedSuggestion.waitForExistence(timeout: 5), clarification.debugDescription)
        remote.press(.select)
        let completion = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Already matches:")).firstMatch
        XCTAssertTrue(completion.waitForExistence(timeout: 30), app.debugDescription)
        openPicker(in: app)
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
    }

    func testGalleryNewOpensTheKeyboardAndBackRestoresFocus() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-shader-requests")
        app.launch()
        let new = waitForAvailableRequest(in: app)
        waitForFocus(card("plasma", in: app))
        remote.press(.up)
        remote.press(.up)
        for _ in 0..<3 where !new.hasFocus { remote.press(.right) }
        waitForFocus(new)
        remote.press(.select)
        waitForKeyboard(in: app)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        app.typeText("Make it warmer")
        remote.press(.menu) // One Back press closes the keyboard and discards the text.
        waitForKeyboardToClose(in: app)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(app.otherElements["shader-picker"].exists)
        waitForFocus(new)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "request-progress").firstMatch.exists)

        remote.press(.select)
        waitForKeyboard(in: app)
        app.typeText("Slow it down\n")
        let sent = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "\nSlow it down")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5), "Discarded text must not come back")
        let completion = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Already matches:")).firstMatch
        XCTAssertTrue(completion.waitForExistence(timeout: 30), app.debugDescription)
    }

    func testNewFromPhotoTakesAPhotoAndSendsItWithoutText() {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-shader-requests", "--ui-test-photo-camera"]
        app.launch()
        _ = waitForAvailableRequest(in: app)
        let newFromPhoto = app.buttons["new-shader-from-photo"]
        waitForFocus(card("plasma", in: app))
        remote.press(.up)
        remote.press(.up)
        for _ in 0..<4 where !newFromPhoto.hasFocus { remote.press(.right) }
        waitForFocus(newFromPhoto)

        remote.press(.select)
        waitForFocus(app.buttons["Take Photo"])
        remote.press(.menu) // Back leaves the camera without a photo.
        XCTAssertTrue(app.buttons["Take Photo"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
        waitForFocus(newFromPhoto)

        remote.press(.select)
        waitForFocus(app.buttons["Take Photo"])
        remote.press(.select)
        XCTAssertTrue(app.buttons["Use Photo"].waitForExistence(timeout: 10), app.debugDescription)
        waitForFocus(app.buttons["Use Photo"])
        let review = XCTAttachment(screenshot: app.screenshot())
        review.name = "Photo review"
        review.lifetime = .keepAlways
        add(review)
        remote.press(.right)
        waitForFocus(app.buttons["Retake"])
        remote.press(.select)
        waitForFocus(app.buttons["Take Photo"])
        remote.press(.select)
        XCTAssertTrue(app.buttons["Use Photo"].waitForExistence(timeout: 10), app.debugDescription)
        waitForFocus(app.buttons["Use Photo"])
        remote.press(.select)
        waitForKeyboard(in: app)
        let keyboard = XCTAttachment(screenshot: app.screenshot())
        keyboard.name = "Keyboard with the photo"
        keyboard.lifetime = .keepAlways
        add(keyboard)
        remote.press(.menu) // Back discards the photo.
        waitForKeyboardToClose(in: app)
        waitForFocus(newFromPhoto)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "request-progress").firstMatch.exists)

        remote.press(.select)
        waitForFocus(app.buttons["Take Photo"])
        remote.press(.select)
        XCTAssertTrue(app.buttons["Use Photo"].waitForExistence(timeout: 10), app.debugDescription)
        waitForFocus(app.buttons["Use Photo"])
        remote.press(.select)
        waitForKeyboard(in: app)
        app.typeText("\n")
        let sent = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "\nCreate a new scene inspired by this photo.")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5), app.debugDescription)
        openPickerAfterCompletion(in: app)
    }

    func testControlCenterWhileTypingKeepsThePromptUnsent() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-shader-requests")
        app.launch()
        openPlaybackInput(in: app)
        app.typeText("Make it")
        remote.press(.home, forDuration: 1.5)
        let system = XCUIApplication(bundleIdentifier: "com.apple.TVSystemUIService")
        let controlCenter = controlCenterButton(in: system)
        XCTAssertTrue(controlCenter.waitForExistence(timeout: 5))
        remote.press(.menu)
        XCTAssertTrue(controlCenter.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        let progress = app.descendants(matching: .any).matching(identifier: "request-progress").firstMatch
        let submission = progress.staticTexts.matching(NSPredicate(format: "NOT label BEGINSWITH %@", "Your text is kept")).firstMatch
        XCTAssertFalse(submission.waitForExistence(timeout: 3), "Leaving the text field must not submit")

        // Control Center can close the keyboard. Select opens it again with the same text.
        if !keyboardDone(in: app).exists { remote.press(.select) }
        waitForKeyboard(in: app)
        app.typeText(" warmer\n")
        waitForKeyboardToClose(in: app)
        let sent = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Make it warmer")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5), "The typed text survives the interruption")
        openPickerAfterCompletion(in: app)
    }

    func testOnScreenDoneKeySubmitsTheRequest() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-shader-requests")
        app.launch()
        openPlaybackInput(in: app)
        app.typeText("Make it warmer")
        let done = keyboardDone(in: app)
        for _ in 0..<6 where !done.hasFocus { remote.press(.down) }
        XCTAssertTrue(done.hasFocus, app.debugDescription)
        remote.press(.select)
        waitForKeyboardToClose(in: app)
        let sent = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "\nMake it warmer")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testBackFromTheKeyboardReturnsToPlayback() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-shader-requests")
        app.launch()
        openPlaybackInput(in: app)
        app.typeText("Make it warmer")
        remote.press(.menu)
        waitForKeyboardToClose(in: app)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertFalse(app.otherElements["shader-picker"].exists)
        waitForFocus(app.otherElements["shader-surface"])
        openPicker(in: app)
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
    }

    /// Confirms that remote presses reach playback again after the keyboard.
    private func openPickerAfterCompletion(in app: XCUIApplication) {
        let completion = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Already matches:")).firstMatch
        XCTAssertTrue(completion.waitForExistence(timeout: 30), app.debugDescription)
        openPicker(in: app)
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
    }

    private func waitForAvailableRequest(in app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        openPicker(in: app)
        let button = app.buttons["new-shader"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == YES AND enabled == YES"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed, app.debugDescription)
        return button
    }

    private func openPlaybackInput(in app: XCUIApplication) {
        _ = waitForAvailableRequest(in: app)
        returnToPlayback(in: app)
        remote.press(.select)
        waitForKeyboard(in: app)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    private func keyboardDone(in app: XCUIApplication) -> XCUIElement { app.buttons["done"].firstMatch }

    private func waitForKeyboard(in app: XCUIApplication) {
        XCTAssertTrue(keyboardDone(in: app).waitForExistence(timeout: 5), app.debugDescription)
    }

    private func waitForKeyboardToClose(in app: XCUIApplication) {
        XCTAssertTrue(keyboardDone(in: app).waitForNonExistence(timeout: 5), app.debugDescription)
    }

    func testFirstLaunchDownloadsCatalogAfterConnectionRetry() {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-download-catalog", "--ui-test-fail-catalog-once"]
        app.launch()
        let message = "Couldn’t load scenes. Check your connection to the Mac and try again."
        XCTAssertTrue(app.staticTexts[message].firstMatch.waitForExistence(timeout: 10))
        remote.press(.select)
        let plasma = card("plasma", in: app)
        XCTAssertTrue(plasma.waitForExistence(timeout: 10))
        let active = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Now showing"), object: plasma)
        XCTAssertEqual(XCTWaiter.wait(for: [active], timeout: 10), .completed)
        waitForFocus(plasma)
        returnToPlayback(in: app)
    }

    func testFirstLaunchOfflineShowsRetryWithoutShaders() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-empty-cache")
        app.launch()
        let message = "Couldn’t load scenes. Check your connection to the Mac and try again."
        XCTAssertTrue(app.staticTexts[message].firstMatch.waitForExistence(timeout: 10))
        remote.press(.select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[message].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(card("plasma", in: app).exists)
        remote.press(.menu)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[message].firstMatch.exists)
    }

    func testCatalogRefreshPreservesFocusPlaybackAndShowsNinthShader() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-refresh-catalog")
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        openPicker(in: app)
        remote.press(.right)
        let aurora = card("aurora", in: app)
        waitForFocus(aurora)
        remote.press(.playPause)
        waitForFocus(aurora)
        XCTAssertEqual(aurora.value as? String, "")
        // The new scene now comes first, so the oldest one starts a third row.
        remote.press(.left)
        let plasma = card("plasma", in: app)
        waitForFocus(plasma)
        XCTAssertEqual(plasma.value as? String, "Now showing")
        remote.press(.down)
        waitForFocus(card("starfield", in: app))
        remote.press(.down) // Nothing is directly below, so focus moves to the last scene.
        waitForFocus(card("iridescent", in: app))
        remote.press(.up)
        waitForFocus(card("kaleidoscope", in: app))
        remote.press(.up)
        let ninth = card("ninth-shader", in: app)
        waitForFocus(ninth)
        XCTAssertTrue(ninth.label.contains("Updated"))
        remote.press(.select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 10))
        openPicker(in: app)
        waitForFocus(ninth)
        XCTAssertEqual(ninth.value as? String, "Now showing")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Remote catalog with preview and update date"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testDefaultLaunchSelectionAndFocusRestoration() {
        let app = launchShowcase()
        openPicker(in: app)
        let plasma = card("plasma", in: app)
        XCTAssertEqual(plasma.value as? String, "Now showing")
        waitForFocus(plasma)
        remote.press(.right)
        waitForFocus(card("aurora", in: app))
        remote.press(.select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 10))
        openPicker(in: app)
        waitForFocus(card("aurora", in: app))
        XCTAssertEqual(card("aurora", in: app).value as? String, "Now showing")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Shader picker"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testPlayPausePreservesPlaybackControls() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-shader-requests")
        app.launch()
        _ = waitForAvailableRequest(in: app)
        returnToPlayback(in: app)

        remote.press(.playPause)
        openPicker(in: app)
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
        returnToPlayback(in: app)

        remote.press(.select)
        waitForKeyboard(in: app)
    }

    func testLeftAndRightSwitchScenesDuringPlayback() {
        let app = launchShowcase()
        remote.press(.right)
        openPickerWhenPlaying("aurora", in: app)
        returnToPlayback("aurora", in: app)
        remote.press(.left)
        openPickerWhenPlaying("plasma", in: app)
        // Arrow presses in the Gallery still move focus without changing playback.
        waitForFocus(card("plasma", in: app))
        remote.press(.right)
        waitForFocus(card("aurora", in: app))
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
    }

    func testBackFromGalleryLeavesTheAppAndKeepsThePlayingScene() {
        let app = launchShowcase()
        openPicker(in: app)
        remote.press(.right)
        waitForFocus(card("aurora", in: app))
        remote.press(.menu)
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(app.otherElements["shader-picker"].waitForExistence(timeout: 5))
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
        waitForFocus(card("aurora", in: app))
        remote.press(.left)
        returnToPlayback(in: app)
        openPicker(in: app)
        waitForFocus(card("plasma", in: app))
    }

    func testRelaunchRestoresLastSuccessfullyActivatedShader() {
        let app = launchShowcase()
        openPicker(in: app)
        remote.press(.right)
        waitForFocus(card("aurora", in: app))
        remote.press(.select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 10))
        app.terminate()
        // Retain this test's storage suite across processes.
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        openPicker(in: app)
        waitForFocus(card("aurora", in: app))
        XCTAssertEqual(card("aurora", in: app).value as? String, "Now showing")
    }

    func testEveryShader() {
        let app = launchShowcase()
        let ids = ["plasma", "aurora", "waves", "kaleidoscope", "starfield", "chrome", "brushed-gold", "iridescent"]
        for (index, id) in ids.enumerated() {
            openPicker(in: app)
            if index > 0 { moveFocus(from: index - 1, to: index) }
            let item = card(id, in: app)
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            waitForFocus(item)
            remote.press(.select)
            XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 10))
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = id
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    func testBackgroundResume() {
        let app = launchShowcase()
        openPicker(in: app)
        remote.press(.right)
        remote.press(.select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 10))
        remote.press(.home)
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let surface = app.otherElements["shader-surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 5))
        waitForFocus(surface)
        openPicker(in: app)
        XCTAssertEqual(card("aurora", in: app).value as? String, "Now showing")
        waitForFocus(card("aurora", in: app))
    }

    func testUnavailableRendererKeepsErrorAndBackReturnsHome() {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-metal-unavailable"]
        app.launch()
        let status = app.staticTexts["shader-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "Metal rendering is unavailable on this device.")
        waitForFocus(app.otherElements["shader-surface"])
        remote.press(.select)
        XCTAssertEqual(status.label, "Metal rendering is unavailable on this device.")
        XCTAssertTrue(app.otherElements["shader-picker"].exists)
        remote.press(.menu)
        waitForBackground(app)
    }

    func testInitialLoadingPreservesOpenPickerAndBrowsingFocus() {
        checkInitialResultPreservesBrowsing(fails: false)
    }

    func testInitialFailurePreservesOpenPickerAndBrowsingFocus() {
        checkInitialResultPreservesBrowsing(fails: true)
    }

    private func checkInitialResultPreservesBrowsing(fails: Bool) {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-hold-initial-shader"]
        if fails { app.launchArguments.append("--ui-test-fail-initial-shader") }
        app.launch()
        XCTAssertTrue(app.staticTexts["Loading Plasma…"].waitForExistence(timeout: 5))
        openPicker(in: app, whilePlaying: false)
        browseToChrome(in: app)
        remote.press(.playPause)
        let text = fails ? "Couldn’t load Plasma" : "Now showing Plasma"
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", text),
                                                object: app.staticTexts["shader-status"])
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 10), .completed)
        XCTAssertTrue(app.otherElements["shader-picker"].exists)
        waitForFocus(card("chrome", in: app))
        XCTAssertFalse(playbackHint(in: app).exists)
    }

    func testStartupBackRestoresLoadingHint() {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-hold-initial-shader"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Loading Plasma…"].waitForExistence(timeout: 5))
        openPicker(in: app, whilePlaying: false)
        remote.press(.menu)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Loading Plasma…"].waitForExistence(timeout: 5))
        remote.press(.playPause)
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 10))
    }

    func testStartupFailureWithoutStorageSuiteBackReturnsHomeAndResumeRecovers() {
        let app = isolatedApp()
        app.launchArguments = ["--ui-test-hold-initial-shader", "--ui-test-fail-initial-shader"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Loading Plasma…"].waitForExistence(timeout: 10))
        openPicker(in: app, whilePlaying: false)
        remote.press(.playPause)
        let failed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Couldn’t load Plasma"),
                                              object: app.staticTexts["shader-status"])
        XCTAssertEqual(XCTWaiter.wait(for: [failed], timeout: 10), .completed)
        remote.press(.menu)
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(app.otherElements["shader-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["shader-status"].label.hasPrefix("Couldn’t load Plasma"))
        remote.press(.right)
        waitForFocus(card("aurora", in: app))
        remote.press(.select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 10))
        openPicker(in: app)
        waitForFocus(card("aurora", in: app))
        XCTAssertEqual(card("aurora", in: app).value as? String, "Now showing")
    }

    func testPickerOpenBackgroundResumeKeepsBrowsingFocus() {
        let app = launchShowcase()
        openPicker(in: app)
        browseToChrome(in: app)
        remote.press(.home)
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(app.otherElements["shader-picker"].waitForExistence(timeout: 5))
        waitForFocus(card("chrome", in: app))
        XCTAssertTrue(app.staticTexts["shader-status"].label.hasPrefix("Now showing Plasma"))
    }

    func testControlCenterPreservesPendingPairingConnection() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-pending-pairing")
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        openPicker(in: app)
        let status = app.staticTexts["mac-connection-status"]
        let pending = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Pairing code:"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [pending], timeout: 10), .completed)
        let code = status.label
        remote.press(.home, forDuration: 1.5)
        let system = XCUIApplication(bundleIdentifier: "com.apple.TVSystemUIService")
        let controlCenter = controlCenterButton(in: system)
        XCTAssertTrue(controlCenter.waitForExistence(timeout: 5))
        waitForFocus(controlCenter)
        remote.press(.menu)
        XCTAssertTrue(controlCenter.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        let resumed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Pairing code:"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [resumed], timeout: 10), .completed)
        XCTAssertEqual(status.label, code, "Control Center replaced the pending TLS connection")
    }

    func testControlCenterPreservesEmptyLocalPickerControlFocusAndPairing() {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-pending-pairing", "--ui-test-empty-cache"]
        app.launch()
        // An empty local catalog opens the picker automatically. Select would activate Change Mac.
        XCTAssertTrue(app.otherElements["shader-picker"].waitForExistence(timeout: 10))
        let status = app.staticTexts["mac-connection-status"]
        let pending = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Pairing code:"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [pending], timeout: 10), .completed)
        let code = status.label
        XCTAssertEqual(app.collectionViews["shader-cards"].cells.count, 0)
        XCTAssertFalse(app.buttons["new-shader"].isEnabled)
        waitForFocus(app.buttons["change-mac"])
        remote.press(.right)
        let check = app.buttons["check-scene-updates"]
        waitForFocus(check)
        remote.press(.home, forDuration: 1.5)
        let system = XCUIApplication(bundleIdentifier: "com.apple.TVSystemUIService")
        let controlCenter = controlCenterButton(in: system)
        XCTAssertTrue(controlCenter.waitForExistence(timeout: 5)); waitForFocus(controlCenter)
        remote.press(.menu)
        XCTAssertTrue(controlCenter.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        waitForFocus(check)
        XCTAssertEqual(status.label, code)
        remote.press(.select)
        XCTAssertFalse(app.alerts["Choose a Mac"].exists, "Select must activate the restored update control")
    }

    func testControlCenterResumeKeepsBrowsingFocus() {
        let app = launchShowcase()
        openPicker(in: app)
        browseToChrome(in: app)
        remote.press(.home, forDuration: 1.5)
        let system = XCUIApplication(bundleIdentifier: "com.apple.TVSystemUIService")
        let button = controlCenterButton(in: system)
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        waitForFocus(button)
        let controlCenter = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        controlCenter.name = "Control Center over picker"
        controlCenter.lifetime = .keepAlways
        add(controlCenter)
        remote.press(.menu)
        XCTAssertTrue(button.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        waitForFocus(card("chrome", in: app))
        XCTAssertTrue(app.otherElements["shader-picker"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Picker after Control Center"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testRepeatedActivationKeepsBrowsingFocus() {
        let app = isolatedApp()
        app.launchArguments += ["--ui-test-repeat-activation"]
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        openPicker(in: app)
        browseToChrome(in: app)
        for _ in 0..<3 {
            remote.press(.playPause)
            waitForFocus(card("chrome", in: app))
        }
    }

    private func browseToChrome(in app: XCUIApplication) {
        waitForFocus(card("plasma", in: app))
        remote.press(.right)
        waitForFocus(card("aurora", in: app))
        remote.press(.down)
        waitForFocus(card("chrome", in: app))
    }

    /// Moves between scenes by their position in the Gallery's four-column grid.
    private func moveFocus(from start: Int, to end: Int) {
        let (rows, columns) = (end / 4 - start / 4, end % 4 - start % 4)
        for _ in 0..<abs(rows) { remote.press(rows > 0 ? .down : .up) }
        for _ in 0..<abs(columns) { remote.press(columns > 0 ? .right : .left) }
    }

    private func waitForFocus(_ element: XCUIElement) {
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasFocus == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed, element.identifier)
    }

    /// Any filter will do, because Up leaves from the focused column.
    private func waitForFilterFocus(in app: XCUIApplication) {
        waitForFocus(app.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@ AND hasFocus == YES", "-filter")).firstMatch)
    }

    private func waitForBackground(_ app: XCUIApplication) {
        let states = [XCUIApplication.State.runningBackground.rawValue,
                      XCUIApplication.State.runningBackgroundSuspended.rawValue] as NSArray
        let backgrounded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "state IN %@", states), object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 5), .completed)
    }

    private func dismissProfilePickerIfShown() {
        let home = XCUIApplication(bundleIdentifier: "com.apple.PineBoard")
        guard home.windows["PBProfilePickerWindow"].waitForExistence(timeout: 2) else { return }
        let system = XCUIApplication(bundleIdentifier: "com.apple.TVSystemUIService")
        let profile = system.buttons.matching(NSPredicate(format: "hasFocus == YES AND label != %@", "Add Profile")).firstMatch
        if profile.exists { remote.press(.select) }
    }

    private func isolatedApp(discovery: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        let url = Bundle(for: HolodeckUITests.self).url(forResource: discovery ? "DiscoveryFixture" : "CatalogFixture", withExtension: "json", subdirectory: "TestSupport")!
        app.launchEnvironment["HOLODECK_UI_TEST_CATALOG"] = try! String(contentsOf: url, encoding: .utf8)
        let suite = "me.haroldmartin.Holodeck.ui-tests." + UUID().uuidString
        app.launchArguments = ["--ui-test-storage-suite", suite]
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launchEnvironment.removeAll()
            app.launchArguments = ["--ui-test-storage-suite", suite, "--ui-test-cleanup-storage-suite"]
            app.launch()
            app.terminate()
        }
        return app
    }

    private func launchShowcase() -> XCUIApplication {
        let app = isolatedApp()
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        return app
    }

    private func playbackHint(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Menu for Gallery")).firstMatch
    }

    private func openPicker(in app: XCUIApplication, whilePlaying: Bool = true) {
        remote.press(whilePlaying ? .menu : .select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForExistence(timeout: 5))
    }

    /// A Gallery opened while a scene loads closes when that scene starts, so it may need opening again.
    private func openPickerWhenPlaying(_ id: String, in app: XCUIApplication) {
        let picker = app.otherElements["shader-picker"]
        let predicate = NSPredicate(format: "exists == YES AND value == %@", "Now showing")
        for _ in 0..<3 {
            // The wait below covers a Gallery that closes before anything sees it open.
            if !picker.exists { remote.press(.menu) }
            let playing = XCTNSPredicateExpectation(predicate: predicate, object: card(id, in: app))
            if XCTWaiter.wait(for: [playing], timeout: 5) == .completed { return }
        }
        XCTFail("\(id) never started playing: \(app.debugDescription)")
    }

    /// Select on the playing scene closes the Gallery. Back would leave the app.
    private func returnToPlayback(_ id: String = "plasma", in app: XCUIApplication) {
        waitForFocus(card(id, in: app))
        XCTAssertEqual(card(id, in: app).value as? String, "Now showing")
        remote.press(.select)
        XCTAssertTrue(app.otherElements["shader-picker"].waitForNonExistence(timeout: 5))
    }

    private func card(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "shader-\(id)").firstMatch
    }

    func testDiscoveryChooserFilteringEmptyResultsAndBack() {
        let app = isolatedApp(discovery: true)
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        openPicker(in: app)
        waitForFocus(card("plasma", in: app))
        for id in ["aurora", "waves", "kaleidoscope"] {
            remote.press(.right)
            waitForFocus(card(id, in: app))
            remote.press(.up)
            waitForFilterFocus(in: app)
            remote.press(.down)
            waitForFocus(card(id, in: app))
        }
        for _ in 0..<3 { remote.press(.left) }
        waitForFocus(card("plasma", in: app))
        remote.press(.up)
        let collection = app.buttons["collection-filter"]
        waitForFocus(collection)
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        remote.press(.down) // All -> Featured
        remote.press(.down) // Featured -> Atmospheric
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(collection.label.contains("Atmospheric"), collection.label)
        waitForFocus(collection)
        remote.press(.down)
        waitForFocus(card("aurora", in: app))
        XCTAssertFalse(card("plasma", in: app).exists)
        let filtered = XCTAttachment(screenshot: app.screenshot())
        filtered.name = "Atmospheric collection keeps Plasma playing"
        filtered.lifetime = .keepAlways
        add(filtered)
        remote.press(.up)
        waitForFocus(collection)
        remote.press(.right)
        let mood = app.buttons["mood-filter"]
        waitForFocus(mood)
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        remote.press(.down) // Any -> Calm
        remote.press(.down) // Calm -> Dreamy
        remote.press(.down) // Dreamy -> Energetic
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["no-matching-shaders"].waitForExistence(timeout: 5))
        waitForFocus(mood)
        remote.press(.right)
        let motion = app.buttons["motion-filter"]
        waitForFocus(motion)
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        remote.press(.down) // Any -> Slow
        remote.press(.select)
        waitForFocus(motion)
        XCTAssertTrue(motion.label.contains("Slow"), motion.label)
        XCTAssertTrue(app.staticTexts["no-matching-shaders"].exists)
        let empty = XCTAttachment(screenshot: app.screenshot())
        empty.name = "Empty intersection retains usable TV controls"
        empty.lifetime = .keepAlways
        add(empty)
        remote.press(.right)
        waitForFocus(app.buttons["reset-filters"])
        remote.press(.select)
        waitForFocus(collection)
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        remote.press(.menu)
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.otherElements["shader-picker"].exists)
        waitForFocus(collection)
        remote.press(.down)
        waitForFocus(card("plasma", in: app)) // Empty results reset to the active shader.
        returnToPlayback(in: app)
    }

    func testRefreshDoesNotRestoreAnOldFilterButtonFocus() {
        let app = isolatedApp(discovery: true)
        app.launchArguments.append("--ui-test-refresh-catalog")
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        openPicker(in: app)
        remote.press(.up)
        let collection = app.buttons["collection-filter"]
        waitForFocus(collection)
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        // Select All again so the active card stays visible after the refresh.
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 5))
        waitForFocus(collection)
        remote.press(.right)
        let mood = app.buttons["mood-filter"]
        waitForFocus(mood)
        remote.press(.playPause)
        waitForFocus(mood)
        remote.press(.down)
        waitForFocus(card("plasma", in: app))
        remote.press(.playPause)
        waitForFocus(card("plasma", in: app))
        XCTAssertEqual(card("plasma", in: app).value as? String, "Now showing")
    }

    func testCachedUpdateFailureStaysInsidePickerAndRetryRecovers() {
        let app = isolatedApp()
        app.launchArguments.append("--ui-test-fail-refresh")
        app.launch()
        XCTAssertTrue(playbackHint(in: app).waitForExistence(timeout: 15))
        XCTAssertFalse(app.otherElements["shader-picker"].exists)
        openPicker(in: app)
        let notice = app.staticTexts["catalog-update-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        remote.press(.up)
        waitForFocus(app.buttons["collection-filter"])
        remote.press(.right)
        let retry = app.buttons["retry-scene-updates"]
        waitForFocus(retry)
        XCTAssertTrue(retry.isEnabled)
        remote.press(.select)
        XCTAssertTrue(notice.waitForNonExistence(timeout: 10))
        waitForFocus(app.buttons["collection-filter"])
        XCTAssertTrue(app.staticTexts["shader-status"].label.hasPrefix("Now showing Plasma"))
    }
}
