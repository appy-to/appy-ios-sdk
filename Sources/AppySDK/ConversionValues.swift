import Foundation
#if os(iOS) && canImport(AdAttributionKit)
import AdAttributionKit
#endif
#if os(iOS) && canImport(StoreKit)
import StoreKit
#endif

public enum AppyCoarseConversionValue: String, Sendable {
    case low
    case medium
    case high
}

public enum AppyConversionValueError: Error, Equatable, Sendable {
    case invalidFineValue
    case unsupported
    case rejected(String)
}

typealias ConversionValueUpdater = (Int, AppyCoarseConversionValue, Bool, @escaping (Error?) -> Void) -> Void

struct ConversionRule {
    let fineValue: Int
    let coarseValue: AppyCoarseConversionValue
    let eventName: String?
    let minRevenue: Decimal?
    let lockWindow: Bool

    static func parse(_ list: [[String: Any]]) -> [ConversionRule] {
        list.compactMap { item in
            guard let fine = item["fineValue"] as? Int, (0...63).contains(fine) else { return nil }
            let rawCoarse = (item["coarseValue"] as? String ?? "low").lowercased()
            let coarse = AppyCoarseConversionValue(rawValue: rawCoarse) ?? .low
            let eventName = (item["eventName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let minRev: Decimal?
            if let number = item["minRevenue"] as? NSNumber {
                minRev = number.decimalValue
            } else {
                minRev = nil
            }
            let lock = item["lockWindow"] as? Bool ?? false
            return ConversionRule(
                fineValue: fine,
                coarseValue: coarse,
                eventName: (eventName?.isEmpty == false) ? eventName : nil,
                minRevenue: minRev,
                lockWindow: lock
            )
        }.sorted { $0.fineValue < $1.fineValue }
    }

    func matches(event name: String, revenue: Decimal?) -> Bool {
        if let expected = eventName, expected != name {
            return false
        }
        if let threshold = minRevenue {
            guard let actual = revenue, actual >= threshold else { return false }
        }
        return eventName != nil || minRevenue != nil
    }
}

extension Appy {
    func receiveConversionSchema(_ raw: [[String: Any]]) {
        conversionRules = ConversionRule.parse(raw)
        defaults.set(try? JSONSerialization.data(withJSONObject: raw), forKey: "conversionSchema")
    }

    func drainPendingConversions() {
        defer { pendingConversions.removeAll() }
        guard trackingOn, !conversionRules.isEmpty else { return }
        let cutoff = now().addingTimeInterval(-60)
        if let best = conversionRules.last(where: { rule in
            pendingConversions.contains { name, amount, date in
                date >= cutoff && rule.matches(event: name, revenue: amount)
            }
        }) { applyConversion(best) }
    }

    func evaluateConversionSchema(event name: String, revenue: Decimal?) {
        if let best = conversionRules.last(where: { $0.matches(event: name, revenue: revenue) }) {
            applyConversion(best)
        }
    }

    private func applyConversion(_ rule: ConversionRule) {
        let applied = defaults.object(forKey: "appliedConversionValue") as? Int ?? -1
        guard trackingOn, rule.fineValue > applied else { return }
        if let active = conversionInFlight {
            if rule.fineValue > max(active, nextConversion?.fineValue ?? -1) { nextConversion = rule }
            return
        }
        conversionInFlight = rule.fineValue
        conversionValues(rule.fineValue, rule.coarseValue, rule.lockWindow) { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.conversionInFlight = nil
                if error == nil {
                    self.defaults.set(rule.fineValue, forKey: "appliedConversionValue")
                } else {
                    self.log(.warning, "Automatic conversion value update failed.")
                }
                if let next = self.nextConversion {
                    self.nextConversion = nil
                    self.applyConversion(next)
                }
            }
        }
    }

    public func updateConversionValue(
        _ fineValue: Int,
        coarseValue: AppyCoarseConversionValue = .low,
        lockWindow: Bool = false,
        completion: ((Error?) -> Void)? = nil
    ) {
        let finish: (Error?) -> Void = { error in
            guard let completion else { return }
            DispatchQueue.main.async { completion(error) }
        }
        guard (0...63).contains(fineValue) else {
            log(.error, "updateConversionValue needs a fine value from 0 to 63, got \(fineValue).")
            finish(AppyConversionValueError.invalidFineValue)
            return
        }
        conversionValues(fineValue, coarseValue, lockWindow) { [weak self] error in
            if let error {
                self?.log(.warning, "Conversion value \(fineValue) was not accepted: \(error.localizedDescription)")
            } else {
                self?.log(.debug, "Conversion value \(fineValue) (\(coarseValue.rawValue)) sent to AdAttributionKit and SKAdNetwork.")
            }
            finish(error)
        }
    }
}

extension Platform {
    static func updateConversionValue(
        _ fineValue: Int,
        _ coarseValue: AppyCoarseConversionValue,
        _ lockWindow: Bool,
        _ done: @escaping (Error?) -> Void
    ) {
        #if os(iOS)
        let group = DispatchGroup()
        let lock = NSLock()
        var firstError: Error?
        var reached = false
        let record: (Error?) -> Void = { error in
            lock.lock()
            if firstError == nil, let error {
                firstError = AppyConversionValueError.rejected(error.localizedDescription)
            }
            lock.unlock()
            group.leave()
        }

        #if canImport(AdAttributionKit)
        if #available(iOS 17.4, *) {
            reached = true
            group.enter()
            let coarse: CoarseConversionValue
            switch coarseValue {
            case .low: coarse = .low
            case .medium: coarse = .medium
            case .high: coarse = .high
            }
            Task {
                do {
                    try await Postback.updateConversionValue(fineValue, coarseConversionValue: coarse, lockPostback: lockWindow)
                    record(nil)
                } catch {
                    record(error)
                }
            }
        }
        #endif

        #if canImport(StoreKit)
        if #available(iOS 16.1, *) {
            reached = true
            group.enter()
            let coarse: SKAdNetwork.CoarseConversionValue
            switch coarseValue {
            case .low: coarse = .low
            case .medium: coarse = .medium
            case .high: coarse = .high
            }
            SKAdNetwork.updatePostbackConversionValue(fineValue, coarseValue: coarse, lockWindow: lockWindow) { error in
                record(error)
            }
        }
        #endif

        guard reached else {
            done(AppyConversionValueError.unsupported)
            return
        }
        group.notify(queue: .global(qos: .utility)) {
            lock.lock()
            let error = firstError
            lock.unlock()
            done(error)
        }
        #else
        done(AppyConversionValueError.unsupported)
        #endif
    }
}
