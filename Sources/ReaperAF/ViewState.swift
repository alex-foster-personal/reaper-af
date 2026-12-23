import SwiftUI

/// SwiftUI's stored-state wrapper, by a name that is not a macro. From the macOS 27 SDK on, `@State`
/// needs a compiler plugin that comes only with full Xcode; this builds with the Command Line Tools too.
typealias ViewState = SwiftUI.State
