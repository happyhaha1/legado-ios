import XCTest

/// End-to-end regressions for product features whose value only shows up in the
/// real app: simplified/traditional body display that has to survive a
/// relaunch, per-book notes that have to survive add → edit → delete across
/// relaunches, and a backup screen whose archive only counts when it is a real
/// ZIP handed to the native export sheet.
///
/// Every test starts from a real, persisted library (`BookLibraryModel.live()`)
/// rather than the in-memory `-uiDemo` library, because the per-book display
/// mode, the notes file and the backup archive only exist in the real
/// container. The local TXT book is imported through the DEBUG
/// `-uiAutomationLocalBookImport` hook, which copies `LEGADO_UI_LOCAL_BOOK_TEXT`
/// through the same `LocalBookService` pipeline as a Files-app import, so no
/// Files browser, no network source and no OCR are involved: every assertion
/// reads rendered text, or the archive the native export sheet is offered.
@MainActor
final class ReaderProductFeaturesUITests: XCTestCase {
    /// `TXT-Paging.txt` is the file the DEBUG import hook stages; the derived
    /// book title is the file stem.
    private static let bookTitle = "TXT-Paging"

    private static let fixtureText = """
    第一章 雨夜
    我们读书的时候听见门外的灯。
    他说话了，这里的故事总会过去。
    第二章 天明
    天亮了，我们继续读书。
    """

    private static let launchArguments = [
        "-defaultHomePage", "bookshelf",
        "-pageAnim", "0",
        "-themeMode", "1",
        "-textSize", "20",
        "-titleMode", "0",
    ]

    /// Switching 正文简繁 must change the visible body immediately and the
    /// choice must still be applied after the app is killed and relaunched.
    func testTextConversionChangesRenderedBodyAndSurvivesRelaunch() throws {
        continueAfterFailure = false
        let app = launchImportingFixtureBook()
        let simplifiedBody = "我们读书的时候听见门外的灯"
        let traditionalBody = "我們讀書的時候聽見門外的燈"

        // Start from 原文 so the assertion holds even if an earlier run left the
        // shared library book in another mode.
        openReaderSettings(app)
        selectTextConversion("原文", in: app)
        app.buttons["完成"].tap()
        waitForReaderBody(app, containing: simplifiedBody)
        XCTAssertFalse(readerBodyText(app).contains(traditionalBody), "原文 must not show traditional body")

        openReaderSettings(app)
        selectTextConversion("繁体", in: app)
        app.buttons["完成"].tap()
        waitForReaderBody(app, containing: traditionalBody)
        XCTAssertFalse(readerBodyText(app).contains(simplifiedBody), "繁体 must not show simplified body")
        attachScreenshot(app, name: "Traditional body")

        leaveReader(app)
        relaunchWithoutImport(app)

        // The persisted per-book choice is applied to the freshly loaded chapter.
        waitForReaderBody(app, containing: traditionalBody)
        XCTAssertFalse(readerBodyText(app).contains(simplifiedBody), "relaunch lost the traditional body")

        // It is still a live setting, not just a stale rendered page.
        openReaderSettings(app)
        selectTextConversion("原文", in: app)
        app.buttons["完成"].tap()
        waitForReaderBody(app, containing: simplifiedBody)
    }

    /// Notes must be created, edited and deleted through the real notes list and
    /// every state must still be there after a relaunch.
    func testBookNotesAddEditDeleteSurviveRelaunch() throws {
        continueAfterFailure = false
        let app = launchImportingFixtureBook()
        let firstBody = "note" + String(UUID().uuidString.filter(\.isHexDigit).prefix(10))
        let secondBody = "note" + String(UUID().uuidString.filter(\.isHexDigit).suffix(10))

        openNotesFromReader(app)
        createNote(firstBody, in: app)
        XCTAssertTrue(app.staticTexts[firstBody].waitForExistence(timeout: 10), "new note missing from list")

        app.staticTexts[firstBody].tap()
        XCTAssertTrue(app.navigationBars["编辑笔记"].waitForExistence(timeout: 10), "edit composer missing")
        let editor = app.textViews["bookNoteEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "note editor missing")
        // Type at the caret instead of deleting a known prefix: where a tap
        // lands inside the editor is not part of the contract, the edit is.
        editor.tap()
        editor.typeText(secondBody)
        let editSave = noteSaveButton(in: app)
        XCTAssertTrue(editSave.waitForExistence(timeout: 5), "edit save button missing")
        editSave.tap()
        XCTAssertTrue(noteText(containing: secondBody, in: app).waitForExistence(timeout: 10), "edited note body missing")
        XCTAssertTrue(noteText(containing: firstBody, in: app).exists, "edit dropped the original note text")
        attachScreenshot(app, name: "Edited note")

        app.buttons["完成"].tap()
        leaveReader(app)
        relaunchWithoutImport(app)

        openNotesFromReader(app)
        dismissAutoComposer(in: app)
        XCTAssertTrue(noteText(containing: secondBody, in: app).waitForExistence(timeout: 10), "edited note lost after relaunch")

        noteText(containing: secondBody, in: app).press(forDuration: 1.2)
        let delete = app.buttons["删除"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "note context menu delete missing")
        delete.tap()
        confirmNoteDeletion(in: app)
        waitForNoText(containing: secondBody, in: app)

        app.buttons["完成"].tap()
        leaveReader(app)
        relaunchWithoutImport(app)

        openNotesFromReader(app)
        dismissAutoComposer(in: app)
        XCTAssertFalse(noteText(containing: secondBody, in: app).waitForExistence(timeout: 5), "deleted note came back after relaunch")
    }

    // MARK: - Backup and WebDAV

    /// 立即备份 must write a real ZIP archive, report that exact file name, list
    /// it under 本地备份, and hand the archive to the native activity sheet
    /// (存储到“文件”). The WebDAV screen must render its native fields without
    /// touching the network.
    func testBackupCreatesZipArchiveAndExportsThroughNativeShareSheet() {
        continueAfterFailure = false
        let app = launchSettingsTab()
        XCTAssertTrue(app.scrollViews["profile.scroll"].waitForExistence(timeout: 30), "我的 settings screen did not appear")

        // 文件与存储 sits below the lazy settings sections, so its row only
        // exists once the scroll reaches it.
        let backupEntry = app.buttons["profile.externaldrive"]
        scrollTo(backupEntry, in: app)
        backupEntry.tap()
        XCTAssertTrue(app.navigationBars["备份与恢复"].waitForExistence(timeout: 10), "备份与恢复 screen did not appear")

        // Backups of earlier runs may still exist; only a name that was absent
        // before this tap proves the app wrote a new archive.
        let previousNames = Set(
            app.staticTexts.matching(NSPredicate(format: "label ENDSWITH '.zip'"))
                .allElementsBoundByIndex.map(\.label)
        )

        let create = app.buttons["立即备份"]
        scrollTo(create, in: app)
        create.tap()

        let status = app.staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH '备份已保存：'"))
            .firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 120), "backup creation never reported a saved archive")
        let fileName = String(status.label.dropFirst("备份已保存：".count))
        XCTAssertTrue(fileName.hasSuffix(".zip"), "backup result is not a ZIP archive: \(status.label)")
        XCTAssertFalse(previousNames.contains(fileName), "creating a backup did not produce a new archive: \(fileName)")

        // The 本地备份 row sits below the scope switches, so it only appears
        // once the list scrolls it into view.
        let archiveName = app.staticTexts[fileName]
        scrollTo(archiveName, in: app)
        attachScreenshot(app, name: "Backup created")

        let rowShare = app.cells.containing(.staticText, identifier: fileName)
            .firstMatch.buttons["分享"].firstMatch
        let shareButton = rowShare.exists ? rowShare : app.buttons["分享"].firstMatch
        XCTAssertTrue(shareButton.waitForExistence(timeout: 10), "本地备份 row for \(fileName) has no 分享 action")
        scrollTo(shareButton, in: app)
        shareButton.tap()

        // The system activity is 存储到/保存到“文件” on a Chinese system and
        // "Save to Files" on an English one; the CI simulator runs English.
        let exportActivity = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label BEGINSWITH '存储到' OR label BEGINSWITH '保存到' OR label == 'Save to Files'"
            ))
            .firstMatch
        XCTAssertTrue(exportActivity.waitForExistence(timeout: 30), "native share sheet never offered a save-to-files activity for \(fileName)")
        // The share sheet captions the archive by its base name and keeps the
        // format and size in a second caption line.
        let archiveBase = fileName.replacingOccurrences(of: ".zip", with: "")
        let sheetCaption = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", archiveBase)).firstMatch
        XCTAssertTrue(sheetCaption.waitForExistence(timeout: 10), "native share sheet does not name the exported archive \(fileName)")
        attachScreenshot(app, name: "Backup export")

        // System chrome follows the simulator language.
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消", "Close", "关闭"])).firstMatch
        if cancel.waitForExistence(timeout: 10) {
            cancel.tap()
        } else {
            app.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(waitForNonexistence(exportActivity, timeout: 15), "share sheet stayed open after cancelling")
        XCTAssertTrue(app.navigationBars["备份与恢复"].waitForExistence(timeout: 5), "did not return to 备份与恢复 after cancelling the export")

        let webDAVLink = app.buttons["WebDAV 云备份"]
        scrollTo(webDAVLink, in: app)
        webDAVLink.tap()
        XCTAssertTrue(app.navigationBars["WebDAV 云备份"].waitForExistence(timeout: 10), "WebDAV screen did not appear")

        let serverField = app.textFields["https://example.com/dav"]
        XCTAssertTrue(serverField.waitForExistence(timeout: 5), "WebDAV server field missing")
        scrollTo(serverField, in: app)
        XCTAssertTrue(serverField.isHittable, "WebDAV server field is not interactive")

        let usernameField = app.textFields["用户名"]
        scrollTo(usernameField, in: app)
        XCTAssertTrue(usernameField.isHittable, "WebDAV 用户名 field is not interactive")

        let passwordField = app.secureTextFields["密码"]
        scrollTo(passwordField, in: app)
        XCTAssertTrue(passwordField.isHittable, "WebDAV 密码 field is not interactive")

        let directoryField = app.textFields["远程目录"]
        scrollTo(directoryField, in: app)
        XCTAssertTrue(directoryField.isHittable, "WebDAV 远程目录 field is not interactive")

        let autoUpload = app.switches["备份后自动上传"]
        scrollTo(autoUpload, in: app)
        XCTAssertTrue(autoUpload.isHittable, "WebDAV auto-upload toggle is not interactive")

        let saveConfig = app.buttons["保存配置"]
        scrollTo(saveConfig, in: app)
        XCTAssertTrue(app.buttons["测试连接并刷新"].exists, "WebDAV connection test action missing")
        attachScreenshot(app, name: "WebDAV configuration")
    }

    // MARK: - Launch and navigation

    private func launchImportingFixtureBook(file: StaticString = #filePath, line: UInt = #line) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = Self.launchArguments + ["-uiAutomationLocalBookImport"]
        app.launchEnvironment["LEGADO_UI_LOCAL_BOOK_TEXT"] = Self.fixtureText
        app.launch()
        openFixtureBook(app, file: file, line: line)
        return app
    }

    private func relaunchWithoutImport(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.terminate()
        app.launchArguments = Self.launchArguments
        app.launchEnvironment.removeValue(forKey: "LEGADO_UI_LOCAL_BOOK_TEXT")
        app.launch()
        openFixtureBook(app, file: file, line: line)
    }

    private func openFixtureBook(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let row = fixtureBookRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 90), "imported TXT-Paging book missing from shelf", file: file, line: line)
        row.tap()
        XCTAssertTrue(app.textViews["reader.text"].waitForExistence(timeout: 60), "reader body missing", file: file, line: line)
    }

    /// The shelf sorts by 最近阅读 and leaving the reader saves progress, so the
    /// book this test read is the first matching row on the next launch.
    private func fixtureBookRow(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH %@", Self.bookTitle))
            .firstMatch
    }

    private func leaveReader(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        showReaderChrome(app)
        let back = app.buttons["返回"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), "reader back button missing", file: file, line: line)
        back.tap()
        XCTAssertTrue(fixtureBookRow(app).waitForExistence(timeout: 30), "shelf did not return", file: file, line: line)
        // ReaderView.onDisappear hands the progress update to a detached Task, and
        // the relaunch below must not race that write: the saved chapter and the
        // 最近阅读 position is what the next launch reads back.
        Thread.sleep(forTimeInterval: 1.5)
    }

    // MARK: - Reader chrome and settings

    private func showReaderChrome(_ app: XCUIApplication) {
        if app.buttons["返回"].waitForExistence(timeout: 1) { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func tapReaderOverflowItem(_ label: String,
                                       in app: XCUIApplication,
                                       file: StaticString = #filePath,
                                       line: UInt = #line) {
        showReaderChrome(app)
        let item = app.buttons[label]
        if !item.waitForExistence(timeout: 2) {
            if #available(iOS 27.1, *) {
                app.openReadingOverflow()
            } else {
                let legacyOverflow = app.buttons["更多"].firstMatch
                XCTAssertTrue(legacyOverflow.waitForExistence(timeout: 5), "reader overflow button missing", file: file, line: line)
                legacyOverflow.tap()
            }
        }
        XCTAssertTrue(item.waitForExistence(timeout: 5), "reader menu item \(label) missing", file: file, line: line)
        item.tap()
    }

    private func openReaderSettings(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        tapReaderOverflowItem("设置", in: app, file: file, line: line)
        XCTAssertTrue(app.navigationBars["阅读设置"].waitForExistence(timeout: 10), "reading settings sheet missing", file: file, line: line)
    }

    private func selectTextConversion(_ title: String,
                                      in app: XCUIApplication,
                                      file: StaticString = #filePath,
                                      line: UInt = #line) {
        let identified = app.descendants(matching: .any)
            .matching(identifier: "readerTextConversionPicker")
            .firstMatch
        let target = identified.exists ? identified : app.buttons["正文简繁"]
        XCTAssertTrue(target.waitForExistence(timeout: 10), "正文简繁 picker missing", file: file, line: line)
        target.tap()
        let option = app.buttons[title]
        if option.waitForExistence(timeout: 5) {
            option.tap()
            return
        }
        let fallback = app.staticTexts[title].firstMatch
        XCTAssertTrue(fallback.waitForExistence(timeout: 5), "正文简繁 option \(title) missing", file: file, line: line)
        fallback.tap()
    }

    private func readerBodyText(_ app: XCUIApplication) -> String {
        (app.textViews["reader.text"].value as? String) ?? ""
    }

    private func waitForReaderBody(_ app: XCUIApplication,
                                   containing text: String,
                                   timeout: TimeInterval = 20,
                                   file: StaticString = #filePath,
                                   line: UInt = #line) {
        let body = app.textViews["reader.text"]
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", text), object: body)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "reader body never showed \(text)", file: file, line: line)
    }

    // MARK: - Notes flow

    private func openNotesFromReader(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        tapReaderOverflowItem("笔记", in: app, file: file, line: line)
        XCTAssertTrue(app.navigationBars["笔记"].waitForExistence(timeout: 10), "notes sheet missing", file: file, line: line)
    }

    /// 笔记 opens the list directly; a composer appears only after 添加笔记 is
    /// tapped, so this tolerates its absence.
    private func dismissAutoComposer(in app: XCUIApplication) {
        let composer = app.navigationBars["新建笔记"]
        guard composer.waitForExistence(timeout: 5) else { return }
        composer.buttons["取消"].tap()
        XCTAssertTrue(app.navigationBars["笔记"].waitForExistence(timeout: 5))
    }

    private func createNote(_ body: String,
                            in app: XCUIApplication,
                            file: StaticString = #filePath,
                            line: UInt = #line) {
        let composer = app.navigationBars["新建笔记"]
        if !composer.waitForExistence(timeout: 5) {
            let identified = app.buttons.matching(identifier: "bookNotesAddButton").firstMatch
            let add = identified.exists ? identified : app.buttons["添加笔记"].firstMatch
            XCTAssertTrue(add.waitForExistence(timeout: 5), "add note button missing", file: file, line: line)
            add.tap()
            XCTAssertTrue(composer.waitForExistence(timeout: 5), "new note composer missing", file: file, line: line)
        }
        let editor = app.textViews["bookNoteEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "note editor missing", file: file, line: line)
        editor.tap()
        editor.typeText(body)
        let save = noteSaveButton(in: app)
        XCTAssertTrue(save.waitForExistence(timeout: 5), "note save button missing", file: file, line: line)
        save.tap()
    }

    private func noteSaveButton(in app: XCUIApplication) -> XCUIElement {
        let identified = app.buttons.matching(identifier: "bookNoteSaveButton").firstMatch
        return identified.exists ? identified : app.buttons["保存"].firstMatch
    }

    /// The delete trigger lives in the row's context menu; the destructive
    /// action itself lives in the confirmation dialog titled 删除这条笔记？.
    private func confirmNoteDeletion(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let title = app.staticTexts["删除这条笔记？"]
        let titledButton = app.buttons["删除这条笔记？"]
        let shown = title.waitForExistence(timeout: 5) || titledButton.waitForExistence(timeout: 2)
        XCTAssertTrue(shown, "note delete confirmation missing", file: file, line: line)
        let buttons = app.buttons.matching(NSPredicate(format: "label == %@", "删除"))
        XCTAssertGreaterThan(buttons.count, 0, "delete confirmation has no 删除 button", file: file, line: line)
        buttons.element(boundBy: buttons.count - 1).tap()
    }

    private func noteText(containing text: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func waitForNoText(containing text: String,
                               in app: XCUIApplication,
                               timeout: TimeInterval = 10,
                               file: StaticString = #filePath,
                               line: UInt = #line) {
        let element = noteText(containing: text, in: app)
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "text containing \(text) is still visible", file: file, line: line)
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Settings surface

    private func launchSettingsTab() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemoTab", "settings", "-themeMode", "1"]
        app.launch()
        return app
    }

    private func scrollTo(_ element: XCUIElement,
                          in app: XCUIApplication,
                          file: StaticString = #filePath,
                          line: UInt = #line) {
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            if element.exists && element.frame.maxY < app.frame.height / 2 {
                app.swipeDown()
            } else {
                app.swipeUp()
            }
        }
        XCTAssertTrue(element.exists && element.isHittable, "could not scroll to \(element)", file: file, line: line)
    }

    private func waitForNonexistence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
