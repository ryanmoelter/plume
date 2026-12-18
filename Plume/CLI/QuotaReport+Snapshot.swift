import Foundation

extension QuotaReport {
    init(_ snapshot: QuotaSnapshot?) {
        guard let snapshot, snapshot.hasReading else {
            self = .empty
            return
        }
        let hasWindows = snapshot.rateLimit.fiveHour != nil || snapshot.rateLimit.sevenDay != nil
        func window(_ window: RateLimitInfo.Window?) -> Window? {
            window.map { Window(percentUsed: Int(($0.utilization * 100).rounded()), resetsAt: $0.resetsAt) }
        }
        let credit = snapshot.credit.map {
            Credit(
                usedCents: $0.usedCents, limitCents: $0.limitCents, remainingCents: $0.remainingCents,
                currency: $0.currency, resetsAt: $0.resetsAt, heardAt: snapshot.creditReceivedAt
            )
        }
        self.init(
            available: true,
            heardAt: snapshot.lastHeardAt,
            windowsHeardAt: hasWindows ? snapshot.receivedAt : nil,
            fiveHour: window(snapshot.rateLimit.fiveHour),
            sevenDay: window(snapshot.rateLimit.sevenDay),
            fable: window(snapshot.rateLimit.fable),
            isUsingOverage: snapshot.rateLimit.isUsingOverage,
            credit: credit
        )
    }
}
