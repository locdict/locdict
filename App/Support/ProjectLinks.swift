import Foundation

/// Addresses of the project on the internet.
enum ProjectLinks {
    /// The page with the released versions. The menu offers to open it in the browser; the app never
    /// looks there by itself. Without an address the menu does not offer it.
    static let releases: URL? = URL(string: "https://github.com/locdict/locdict/releases")
}
