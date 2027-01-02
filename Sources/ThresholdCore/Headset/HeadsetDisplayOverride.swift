import Foundation

/// macOS marks some headsets' displays as head-mounted and keeps them off the desktop, where Monado can't reach them.
/// An override in /Library, which takes an administrator's password, lifts that for one display.
public struct HeadsetDisplayOverride: Sendable, Equatable {
    /// The display's EDID vendor and product.
    public var vendorID: Int
    public var productID: Int

    public init(vendorID: Int, productID: Int) {
        self.vendorID = vendorID
        self.productID = productID
    }

    public static let appleFolder = URL(fileURLWithPath: "/System/Library/Displays/Contents/Resources/Overrides")
    public static let localFolder = URL(fileURLWithPath: "/Library/Displays/Contents/Resources/Overrides")

    public func file(in folder: URL) -> URL {
        folder.appending(path: String(format: "DisplayVendorID-%x/DisplayProductID-%x", vendorID, productID))
    }

    private static func isHeadMounted(_ file: URL) -> Bool? {
        guard let data = try? Data(contentsOf: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["is-hmd"] as? Bool
    }

    /// Whether macOS hides the display.
    public func isHidden(apple: URL = appleFolder, local: URL = localFolder) -> Bool {
        (Self.isHeadMounted(file(in: local)) ?? Self.isHeadMounted(file(in: apple))) == true
    }

    /// Whether an override in /Library shows it.
    public func isLifted(local: URL = localFolder) -> Bool { Self.isHeadMounted(file(in: local)) == false }

    /// A shell script that shows the display. It starts from the override already there, or Apple's, which may hold
    /// more than this one setting.
    public func showScript(apple: URL = appleFolder, local: URL = localFolder) -> String {
        let target = Self.quoted(file(in: local).path), source = Self.quoted(file(in: apple).path)
        let folder = Self.quoted(file(in: local).deletingLastPathComponent().path)
        return """
            set -e
            umask 022
            mkdir -p \(folder)
            new=$(mktemp \(folder)/.threshold-xr.XXXXXX)
            trap 'rm -f "$new"' EXIT
            if [ -f \(target) ]; then cat \(target) > "$new"; elif [ -f \(source) ]; then cat \(source) > "$new"; else rm -f "$new"; fi
            set_key() { /usr/libexec/PlistBuddy -c "Delete :$1" "$new" >/dev/null 2>&1 || true; /usr/libexec/PlistBuddy -c "Add :$1 $2 $3" "$new" >/dev/null; }
            set_key DisplayVendorID integer \(vendorID)
            set_key DisplayProductID integer \(productID)
            set_key is-hmd bool false
            chmod 644 "$new"
            mv -f "$new" \(target)
            """
    }

    /// A shell script that goes back to what macOS does by itself.
    public func hideScript(local: URL = localFolder) -> String { "rm -f \(Self.quoted(file(in: local).path))" }

    private static func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
