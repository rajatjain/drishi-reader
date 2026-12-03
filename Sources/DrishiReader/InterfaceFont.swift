import AppKit

enum InterfaceFont {
  static let body = NSFont.systemFont(ofSize: 13)
  static let action = NSFont.systemFont(ofSize: 13, weight: .medium)
  static let secondary = NSFont.systemFont(ofSize: 12)
  static let actionDigits = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
  static let secondaryDigits = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
}
