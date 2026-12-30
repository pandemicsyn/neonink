import Foundation

package enum FieldNotesResources {
    package static var folder: URL? {
        // The signed app and staged demo carry the allowlisted files directly.
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        return bundle.resourceURL?.appendingPathComponent("Field Notes", isDirectory: true)
    }
}
