import CoreGraphics

enum Spacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let sm: CGFloat = 12
    static let md: CGFloat = 16
    static let lg: CGFloat = 24
    static let xl: CGFloat = 32
    static let xxl: CGFloat = 48
    static let screen: CGFloat = 24
}

enum Radius {
    static let sm: CGFloat = 6
    static let md: CGFloat = 10
    static let floating: CGFloat = 16
    /// A cover has the corners of a book.
    static let cover: CGFloat = 2
}

/// The smallest area a finger hits reliably.
let minimumTarget: CGFloat = 44
