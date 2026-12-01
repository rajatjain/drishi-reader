import PDFKit

// Fixed sRGB swatches match the color written into the PDF in either appearance.
private let highlightYellow = color("#FFE45C")
private let underlineRed = color("#FF3B30")
private let strikethroughBlue = color("#007AFF")

let markupSwatches: [(String, NSColor)] = [
  ("Yellow", highlightYellow), ("Orange", color("#FF9500")), ("Green", color("#34C759")),
  ("Blue", strikethroughBlue), ("Red", underlineRed), ("Purple", color("#AF52DE")),
]

struct MarkupColors {
  var preferences: UserDefaults = .standard

  func color(for type: PDFAnnotationSubtype) -> NSColor {
    if let rgb = preferences.array(forKey: key(type)) as? [Double],
       rgb.count == 3, rgb.allSatisfy({ (0...1).contains($0) }) {
      return NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
    }
    switch type {
    case .underline: return underlineRed
    case .strikeOut: return strikethroughBlue
    default: return highlightYellow
    }
  }

  func remember(_ color: NSColor, for type: PDFAnnotationSubtype) {
    guard let rgb = color.usingColorSpace(.sRGB) else { return }
    preferences.set([rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { min(1, max(0, $0)) },
                    forKey: key(type))
  }

  private func key(_ type: PDFAnnotationSubtype) -> String {
    "annotation.color." + type.rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }
}
