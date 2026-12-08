import AppKit

/// Separators with no visible row between them, or at the top or bottom of the menu, draw as a
/// double or stray line. That happens whenever every row of a group hides itself, e.g. on a fresh
/// install (no history rows) in Dictation only (no Chat row).
///
/// Untagged separators are owned by no other rule, so this pass decides their visibility on every
/// refresh: it shows them all, then hides the redundant ones. Tagged separators (Stop, proposals,
/// Finish setup, Chat) keep whatever their owner set and are never touched here.
enum StatusMenuSeparators {
  static func hideRedundant(in items: [NSMenuItem]) {
    for item in items where item.isSeparatorItem && item.tag == 0 {
      item.isHidden = false
    }
    // True at the start, so a separator before the first visible row counts as redundant.
    var lastVisibleWasSeparator = true
    for item in items where !item.isHidden {
      guard item.isSeparatorItem else {
        lastVisibleWasSeparator = false
        continue
      }
      if lastVisibleWasSeparator && item.tag == 0 {
        item.isHidden = true
      } else {
        lastVisibleWasSeparator = true
      }
    }
    if let last = items.last(where: { !$0.isHidden }), last.isSeparatorItem, last.tag == 0 {
      last.isHidden = true
    }
  }
}
