import Foundation

struct AdvertisingConsent: Codable, Equatable {
    var userData: Bool
    var personalization: Bool
    var attAuthorized: Bool
    var tracking: Bool
    var advertisingId: UUID?
    var revision: Int64 = 0

    var allowsAdvertising: Bool { tracking && userData && attAuthorized }

    func apply(to body: inout [String: Any]) {
        body["trackingEnabled"] = tracking
        body["adConsent"] = [
            "userData": userData, "personalization": personalization,
            "attAuthorized": attAuthorized, "revision": revision
        ]
        body["advertisingId"] = advertisingId?.uuidString.lowercased()
    }
}

extension Appy {
    var advertisingAPI: URL? {
        guard let configuration else { return nil }
        if let override = configuration.advertisingAPIBaseURL {
            guard override.scheme == "https", let host = override.host,
                  host.lowercased() != configuration.apiBaseURL.host?.lowercased(),
                  override.user == nil, override.password == nil, override.query == nil, override.fragment == nil else {
                return nil
            }
            return override
        }
        guard configuration.apiBaseURL.host == "api.appy.to" else { return nil }
        return URL(string: "https://ads-api.appy.to")
    }

    func refreshAdConsent() {
        updateAdConsent(userData: adConsent?.userData ?? false,
                        personalization: adConsent?.personalization ?? false,
                        advertisingId: adConsent?.advertisingId?.uuidString)
    }

    func updateAdConsent(userData: Bool, personalization: Bool, advertisingId: String?) {
        let authorized = trackingOn && attAuthorized()
        var next = AdvertisingConsent(
            userData: trackingOn && userData,
            personalization: trackingOn && userData && personalization,
            attAuthorized: authorized,
            tracking: trackingOn,
            advertisingId: nil,
            revision: adConsent?.revision ?? 0
        )
        if next.allowsAdvertising, let advertisingId, let id = UUID(uuidString: advertisingId),
           id.uuidString != "00000000-0000-0000-0000-000000000000" {
            next.advertisingId = id
        }
        guard next != adConsent else { return }
        next.revision += 1
        adConsent = next
        defaults.set(try? JSONEncoder().encode(next), forKey: "adConsent")
    }

    func acknowledgeAdConsent(_ revision: Int64) {
        guard revision > acknowledgedAdConsentRevision else { return }
        acknowledgedAdConsentRevision = revision
        defaults.set(NSNumber(value: revision), forKey: "adConsentAcknowledgedRevision")
    }

    func syncAdConsent(allowRevocation: Bool = false) {
        guard configuration != nil, adConsent != nil,
              firstOpenCompleted || (allowRevocation && adConsent?.allowsAdvertising == false) else { return }
        refreshAdConsent()
        guard let consent = adConsent, consent.revision > acknowledgedAdConsentRevision,
              adConsentInFlightRevision != consent.revision,
              !consent.allowsAdvertising || advertisingAPI != nil else { return }
        var body: [String: Any] = [
            "installId": installId, "firstLaunch": false,
            "device": ["platform": "ios"], "consentOnly": true
        ]
        consent.apply(to: &body)
        adConsentInFlightRevision = consent.revision
        post("v1/sdk/open", body) { [weak self] status, _, _ in
            guard let self else { return }
            if self.adConsentInFlightRevision == consent.revision {
                self.adConsentInFlightRevision = nil
            }
            if (200...299).contains(status) {
                self.acknowledgeAdConsent(consent.revision)
            }
            if self.adConsent?.revision != consent.revision {
                self.syncAdConsent()
            }
        }
    }
}
