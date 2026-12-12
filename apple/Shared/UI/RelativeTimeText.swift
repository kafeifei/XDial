import SwiftUI

/// "2小时前": how long ago `date` was, in the system's words (`.relative(presentation: .named)`, as
/// the source rows have it), kept current by itself: redrawn every minute, counted from `date` so
/// "1分钟前" turns into "2分钟前" on time. The system writes no space between the number and the unit
/// in Chinese, and offers no option for one; left as it is.
public struct RelativeTimeText: View {
    public let date: Date

    public init(date: Date) {
        self.date = date
    }

    public var body: some View {
        TimelineView(.periodic(from: date, by: 60)) { _ in
            // Formatted here, not `Text(date, format:)`: a new string each tick is what makes the
            // text change; the same date and format may be taken as nothing to redraw.
            Text(date.formatted(.relative(presentation: .named)))
        }
    }
}
