import AppKit
import MacSplorerCore
import MacSplorerS3

/// One action in the shared folder context menu (right-clicking a folder in the
/// tree or the Favorites pane). Carried as a menu item's `representedObject`.
final class FolderMenuAction: NSObject {
    enum Kind {
        case open, openInNewWindow, openInTerminal
        case cut, copy, pasteInto, duplicate, rename, trash
        case reveal, copyPath, addFavorite, removeFavorite
        case eject, getInfo, calculateSizes, copyPublicLink, setPublicAddress
    }
    let kind: Kind
    let url: URL
    init(_ kind: Kind, _ url: URL) { self.kind = kind; self.url = url }
}

/// The standard folder context menu — one definition shared by the folder tree
/// and the Favorites pane (and kept in step with the details pane's). Build it
/// with `make`; dispatch a clicked item with `perform` / `performNew`.
enum FolderContextMenu {
    /// Build the menu for `url`. Plain items route to `action` (carrying a
    /// `FolderMenuAction`); the New ▸ submenu routes to `newAction` (carrying a
    /// `NewMenuChoice`, via `NewDocument`).
    static func make(for url: URL, target: AnyObject,
                     action: Selector, newAction: Selector) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ kind: FolderMenuAction.Kind, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = FolderMenuAction(kind, url)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        // What this folder's place allows: putting things into it, and moving,
        // renaming or deleting it (a question for the folder it's in).
        let canAdd = LocationPermissions.canAdd(into: url)
        let canRemove = LocationPermissions.canRemove(url)
        let canAddBeside = LocationPermissions.parent(of: url).map(LocationPermissions.canAdd(into:)) ?? false
        add("Open", .open)
        add("Open in New Window", .openInNewWindow)
        // Recents is a view, not a folder on disk: it can't be renamed, trashed,
        // copied, opened in Terminal or pasted into, so it offers only ways to open it.
        if RecentsProvider.isRecents(url) {
            menu.addItem(.separator())
            if Favorites.shared.contains(url) {
                add("Remove from Favorites", .removeFavorite)
            } else {
                add("Add to Favorites", .addFavorite)
            }
            return menu
        }
        add("Open in Terminal", .openInTerminal)
        if canAdd {
            menu.addItem(NewDocument.submenuItem(for: url, target: target, action: newAction))
        }
        menu.addItem(.separator())
        add("Cut", .cut, enabled: canRemove)
        add("Copy", .copy)
        // Greyed when there's nothing to paste, rather than missing — see the
        // details pane's menu for why.
        let paste = NSMenuItem(title: "Paste into “\((url as NSURL).lastPathComponent ?? url.lastPathComponent)”",
                               action: action, keyEquivalent: "")
        paste.target = target
        paste.representedObject = FolderMenuAction(.pasteInto, url)
        paste.isEnabled = canAdd && Clipboard.shared.canPaste
        menu.addItem(paste)
        add("Duplicate", .duplicate, enabled: canAddBeside)
        menu.addItem(.separator())
        // The Copy commands together, as in the details pane's menus.
        add("Copy Path", .copyPath)
        if url.scheme == S3Location.scheme, case .prefix = S3Location.parse(url) {
            add("Copy Public Link", .copyPublicLink)
            if S3PublicLinkCommand.isBucket(url) {
                add("Set Public Address…", .setPublicAddress)
            }
        }
        menu.addItem(.separator())
        add("Rename", .rename, enabled: LocationPermissions.canRename(url))
        add("Move to Trash", .trash, enabled: canRemove)
        menu.addItem(.separator())
        add("Reveal in Finder", .reveal)
        menu.addItem(.separator())
        if Favorites.shared.contains(url) {
            add("Remove from Favorites", .removeFavorite)
        } else {
            add("Add to Favorites", .addFavorite)
        }
        if isEjectableVolume(url) {
            menu.addItem(.separator())
            add("Eject", .eject)
        }
        menu.addItem(.separator())
        add("Calculate Folder Sizes…", .calculateSizes)
        add("Get Info", .getInfo)
        return menu
    }

    /// Whether `url` is the mount point of an ejectable volume (a mounted disk,
    /// image, RAM disk, network share — but not the boot disk or a normal folder).
    static func isEjectableVolume(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeIsRootFileSystemKey]),
              values.volumeIsRootFileSystem != true,
              let volumeRoot = values.volume else { return false }
        return volumeRoot.standardizedFileURL == url.standardizedFileURL
    }

    /// Eject the volume at `url`, reporting a failure (e.g. "in use") in a dialog.
    static func eject(_ url: URL) {
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t eject “\(url.lastPathComponent)”."
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    /// Run a clicked action. `open` shows the folder; `command` performs a file
    /// operation (the host routes it to the model). Everything else is intrinsic.
    static func perform(_ action: FolderMenuAction,
                        open: (URL) -> Void, command: (FolderCommand, URL) -> Void) {
        let url = action.url
        switch action.kind {
        case .open: open(url)
        case .openInNewWindow: (NSApp.delegate as? AppDelegate)?.openWindow(showing: url)
        case .openInTerminal: Shell.openInTerminal(url)
        case .cut: command(.cut, url)
        case .copy: command(.copy, url)
        case .pasteInto: command(.pasteInto, url)
        case .duplicate: command(.duplicate, url)
        case .rename: command(.rename, url)
        case .trash: command(.trash, url)
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([url])
        case .copyPath:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        case .addFavorite: Favorites.shared.add(url)
        case .removeFavorite: Favorites.shared.remove(url)
        case .eject: eject(url)
        case .getInfo: (NSApp.delegate as? AppDelegate)?.presentGetInfo(for: url)
        case .calculateSizes: (NSApp.delegate as? AppDelegate)?.calculateFolderSizes(for: url)
        case .copyPublicLink:
            let force = NSEvent.modifierFlags.contains(.option)
            MainActor.assumeIsolated { S3PublicLinkCommand.copy([url], forcePrompt: force) }
        case .setPublicAddress:
            // Menu actions run on the main thread; say so to the compiler.
            MainActor.assumeIsolated { S3PublicLinkCommand.setAddress(forBucketURL: url) }
        }
    }

    /// Run a New ▸ submenu choice.
    static func performNew(_ choice: NewMenuChoice, command: (FolderCommand, URL) -> Void) {
        switch choice.kind {
        case .folder: command(.newFolder, choice.directory)
        case .document(let type): command(.newDocument(type), choice.directory)
        case .internetShortcut: command(.internetShortcut, choice.directory)
        }
    }
}
