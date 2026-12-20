import SwiftUI

extension IconSymbol {
    /// The symbol as a SwiftUI image, for the surfaces Apple draws only in SwiftUI.
    var image: Image {
        switch self {
        case .system(let name): Image(systemName: name)
        case .custom(let asset): Image(asset)
        }
    }
}
