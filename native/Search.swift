// The matching kernel in vendor/ is AltTab's GPLv3 SearchTestable.swift.
// Swift indexes grapheme clusters. AppKit highlight ranges use UTF-16.
import Foundation

@_cdecl("rt_rank")
func rtRank(_ query: UnsafePointer<CChar>, _ text: UnsafePointer<CChar>,
            _ start: UnsafeMutablePointer<UInt32>, _ length: UnsafeMutablePointer<UInt32>) -> Int32 {
    let value = String(cString: text)
    guard let match = SearchTestable.tierMatch(query: String(cString: query), text: value) else { return 0 }
    let first = value.index(value.startIndex, offsetBy: match.span.lowerBound)
    let last = value.index(first, offsetBy: match.span.count)
    let span = NSRange(first..<last, in: value)
    start.pointee = UInt32(span.location)
    length.pointee = UInt32(span.length)
    return Int32(match.score)
}
