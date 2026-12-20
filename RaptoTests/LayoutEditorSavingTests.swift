import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Saving layouts and Focus Mode zones")
struct LayoutEditorSavingTests {
    private let size = CGSize(width: 1000, height: 800)
    private let liveFrame = CGRect(x: 500, y: 100, width: 500, height: 400)
    private let expectedFrame = CGRect(x: 0.5, y: 0.375, width: 0.5, height: 0.5)

    @Test("Save Layout uses the live frame without a checkmark and keeps the zone ID and order")
    func saveLayoutDuringEdit() throws {
        let state = AppState(startServices: false)
        state.startCustomGridCreation()
        let zones = PredefinedTemplates.halvesVertical.zones
        state.tempZones = zones
        let edit = ZoneEditorState(editingZoneID: zones[1].id, frame: liveFrame)
        state.saveCustomTemplate(name: "  Two  ", editedZone: edit.editedZone(in: zones, size: size))

        let saved = try #require(state.customTemplates.first)
        #expect(saved.name == "Two")
        #expect(saved.zones == [zones[0], Zone(id: zones[1].id, relativeFrame: expectedFrame, fillOrder: zones[1].fillOrder)])
        #expect(!state.isCreatingCustomGrid)
        #expect(state.tempZones.isEmpty)
    }

    @Test("Save Zone uses the edited frame in Focus Mode")
    func saveFocusZoneDuringEdit() {
        let state = AppState(startServices: false)
        state.startFocusZoneCreation()
        let zone = PredefinedTemplates.halvesVertical.zones[0]
        state.tempZones = [zone]
        let edit = ZoneEditorState(editingZoneID: zone.id, frame: liveFrame)
        state.saveFocusZoneFromTemp(editedZone: edit.editedZone(in: state.tempZones, size: size))
        #expect(state.focusModeZone == expectedFrame)
        #expect(!state.isCreatingFocusZone)
        #expect(state.tempZones.isEmpty)
    }

    @Test("An unplaced draft or removed zone cannot overwrite a placed zone")
    func ignoreDraftAndStaleEdit() {
        let zones = PredefinedTemplates.halvesVertical.zones
        let draft = ZoneEditorState(frame: liveFrame)
        #expect(draft.editedZone(in: zones, size: size) == nil)
        let removed = ZoneEditorState(editingZoneID: zones[0].id, frame: liveFrame)
        #expect(removed.editedZone(in: [zones[1]], size: size) == nil)
    }

    @Test("A failed write leaves the edited draft and name intact, then retry saves exactly once")
    func failedSaveAndRetry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A directory at the destination makes the atomic write fail even with elevated privileges.
        let blockedFile = folder.appendingPathComponent("custom_templates.json")
        try FileManager.default.createDirectory(at: blockedFile, withIntermediateDirectories: true)
        let storage = CustomTemplateStorage(storageDirectory: folder)
        let state = AppState(startServices: false, customTemplateStorage: storage)
        let existing = PredefinedTemplates.quarters
        state.customTemplates = [existing]
        state.startCustomGridCreation()
        state.customTemplateName = "Reading"
        let zone = Zone(relativeFrame: CGRect(x: 0, y: 0, width: 1, height: 1), fillOrder: 0)
        state.tempZones = [zone]
        let edit = ZoneEditorState(editingZoneID: zone.id, frame: liveFrame)
        let updated = try #require(edit.editedZone(in: state.tempZones, size: size))
        #expect(!state.saveCustomTemplate(name: state.customTemplateName, editedZone: updated))
        #expect(state.customTemplates == [existing])
        #expect(state.isCreatingCustomGrid)
        #expect(state.customTemplateName == "Reading")
        #expect(state.tempZones == [updated])

        try FileManager.default.removeItem(at: blockedFile)
        #expect(state.saveCustomTemplate(name: state.customTemplateName))
        let saved = storage.loadTemplates()
        #expect(saved == state.customTemplates)
        #expect(saved.count == 2)
        #expect(saved.first == existing)
        #expect(saved.last?.name == "Reading")
        #expect(saved.last?.zones == [updated])
        #expect(!state.isCreatingCustomGrid)
        #expect(state.customTemplateName.isEmpty)
        #expect(state.tempZones.isEmpty)
    }

    @Test("A locked editor cannot leave a shortcut behind when deleting its layout")
    func deleteWhileShortcutsAreReadOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = CustomTemplateStorage(storageDirectory: folder)
        let state = AppState(startServices: false, customTemplateStorage: storage)
        let bound = GridTemplate(name: "With shortcut", icon: "square", zones: PredefinedTemplates.quarters.zones)
        let free = GridTemplate(name: "Other", icon: "square", zones: PredefinedTemplates.quarters.zones)
        state.customTemplates = [bound, free]
        try storage.saveTemplates(state.customTemplates)
        state.templateHotkeys = [
            TemplateHotkey(templateID: bound.id, templateName: bound.name, keyCode: 0x4F, modifiers: 0)
        ]
        state.shortcutRecoveryState = state.shortcutEditorState
        #expect(!state.deleteCustomTemplate(bound))
        #expect(state.hotkey(for: bound) != nil)
        #expect(state.deleteCustomTemplate(free))
        #expect(state.customTemplates == [bound])
        #expect(storage.loadTemplates() == [bound])
    }

    @Test("Failed rename and delete keep the selected layout and its references intact")
    func failedRenameAndDelete() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder)
        let storage = CustomTemplateStorage(storageDirectory: folder)
        let state = AppState(startServices: false, customTemplateStorage: storage)
        let template = GridTemplate(name: "Original", icon: "square", zones: PredefinedTemplates.quarters.zones)
        state.customTemplates = [template]
        state.selectedTemplate = template
        state.defaultTemplateForNewSpaces = template.id
        state.dragSnapPickerTemplateIDs = [template.id]

        #expect(!state.renameCustomTemplate(template, newName: "Updated"))
        #expect(state.customTemplates == [template])
        #expect(state.selectedTemplate == template)
        #expect(!state.deleteCustomTemplate(template))
        #expect(state.customTemplates == [template])
        #expect(state.selectedTemplate == template)
        #expect(state.defaultTemplateForNewSpaces == template.id)
        #expect(state.dragSnapPickerTemplateIDs == [template.id])

        try FileManager.default.removeItem(at: folder)
        #expect(state.renameCustomTemplate(template, newName: "Updated"))
        #expect(state.selectedTemplate?.name == "Updated")
        #expect(storage.loadTemplates() == state.customTemplates)
        #expect(state.deleteCustomTemplate(template))
        #expect(storage.loadTemplates().isEmpty)
        #expect(state.selectedTemplate == nil)
        #expect(state.defaultTemplateForNewSpaces == nil)
        #expect(state.dragSnapPickerTemplateIDs.isEmpty)
    }
}
