import AppKit

struct LiveFoldMap {
    let hidden: [Range<Int>]
    private let joins: [Int]
    init(_ hidden: [Range<Int>]) {
        self.hidden = hidden
        var removed = 0
        joins = hidden.map { span in
            defer { removed += span.count }
            return span.lowerBound - removed
        }
    }

    func contains(_ offset: Int) -> Bool {
        guard let i = previous({ hidden[$0].lowerBound <= offset }) else { return false }
        return hidden[i].contains(offset)
    }

    func span(endingAt offset: Int) -> Range<Int>? {
        guard let i = previous({ hidden[$0].lowerBound < offset }), hidden[i].upperBound == offset else { return nil }
        return hidden[i]
    }

    private func previous(_ included: (Int) -> Bool) -> Int? {
        var low = 0, high = hidden.count
        while low < high {
            let mid = (low + high) / 2
            if included(mid) { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }

    func visible(_ n: Int) -> Int {
        guard let i = previous({ hidden[$0].lowerBound <= n }) else { return n }
        return joins[i] + max(0, n - hidden[i].upperBound)
    }

    func full(_ n: Int) -> Int {
        guard let i = previous({ joins[$0] <= n }) else { return n }
        return hidden[i].upperBound + (n - joins[i])
    }

    func visible(_ r: NSRange) -> NSRange {
        guard r.location != NSNotFound else { return r }
        return NSRange(visible(r.location)..<visible(NSMaxRange(r)))
    }

    func full(_ r: NSRange, length: Int) -> NSRange? {
        guard r.location >= 0, r.length >= 0, r.location <= visible(length), r.length <= visible(length) - r.location else { return nil }
        if r.length == 0, r.location == visible(length), let last = hidden.last, last.upperBound == length {
            return NSRange(location: max(0, last.lowerBound - 1), length: 0)
        }
        let start = full(r.location)
        return NSRange(start..<(r.length == 0 ? start : full(NSMaxRange(r) - 1) + 1))
    }

    func text(_ storage: NSTextStorage, _ range: NSRange) -> NSAttributedString? {
        guard let r = full(range, length: storage.length) else { return nil }
        let output = NSMutableAttributedString()
        var p = r.location
        for span in hidden where span.lowerBound >= p && span.lowerBound < NSMaxRange(r) {
            output.append(storage.attributedSubstring(from: NSRange(p..<span.lowerBound)))
            p = span.upperBound
        }
        output.append(storage.attributedSubstring(from: NSRange(p..<NSMaxRange(r))))
        return output
    }
}
