import Foundation

protocol AppyTransport {
    func send(_ request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void)
}

extension URLSession: AppyTransport {
    func send(_ request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        dataTask(with: request, completionHandler: completion).resume()
    }
}

extension Appy {
    static let maximumAttempts = 3
    static let maximumInlineRetryAfter: TimeInterval = 10

    static func isRetryable(_ status: Int) -> Bool {
        status == 0 || status == 429 || status >= 500
    }

    func sendOpen(_ url: URL?, isLaunch: Bool) {
        let firstLaunch = trackingOn && !hasSentOpen && !firstOpenCompleted
        let generation = trackingGeneration
        let tracked = trackingOn
        if tracked { hasSentOpen = true }
        else if url != nil { resolvedExplicitLink = true }
        var body: [String: Any] = [
            "installId": installId,
            "openId": isLaunch ? launchOpenId : UUID().uuidString,
            "firstLaunch": firstLaunch,
            "trackingEnabled": trackingOn,
            "device": Platform.deviceValues().merging(capturedDevice) { _, captured in captured },
            "app": Platform.appValues(),
            "sdkVersion": Appy.sdkVersion
        ]
        body["wrapper"] = configuration?.wrapper
        body["wrapperVersion"] = configuration?.wrapperVersion
        body["url"] = url?.absoluteString
        body["userId"] = trackingOn ? userIdValue : nil
        if firstLaunch {
            defaults.set(launchOpenId, forKey: "pendingOpenId")
            body["appleAdsToken"] = appleAdsToken()
        }
        if adConsent != nil {
            refreshAdConsent()
        }
        let consent = adConsent.flatMap { !$0.allowsAdvertising || advertisingAPI != nil ? $0 : nil }
        consent?.apply(to: &body)
        log(.debug, "Opening session (firstLaunch \(firstLaunch), url \(url?.absoluteString ?? "none")).")
        post("v1/sdk/open", body) { [weak self] status, json, _ in
            guard let self else { return }
            if tracked && generation != self.trackingGeneration {
                // The server may have stored the grant even if its reply arrived late.
                self.syncAdConsent(allowRevocation: true)
                if let url { self.deliver(.found(Links.localLink(for: url, domains: self.linkDomains))) }
                return
            }
            if (200...299).contains(status), let consent {
                self.acknowledgeAdConsent(consent.revision)
            }
            self.finishOpen(url: url, firstLaunch: firstLaunch, isLaunch: isLaunch, status: status, json: json)
            self.syncAdConsent()
        }
    }

    func finishOpen(url: URL?, firstLaunch: Bool, isLaunch: Bool, status: Int, json: [String: Any]?) {
        let answer = (200...299).contains(status) ? json : nil
        if isLaunch, trackingOn, let answer {
            // The previous API omitted the field when the last rule was removed.
            if let schema = answer["conversionSchema"] as? [[String: Any]] {
                receiveConversionSchema(schema)
            } else if answer["conversionSchema"] == nil && answer["installId"] is String {
                receiveConversionSchema([])
            }
        }
        if let answer, firstLaunch, trackingOn {
            firstOpenCompleted = true
            defaults.removeObject(forKey: "pendingOpenId")
            defaults.set(true, forKey: "firstOpenCompleted")
            if let attribution = answer["attribution"] as? [String: Any] {
                receiveAttribution(attribution)
            }
        }
        let served = (answer?["deepLink"] as? [String: Any]).map { Links.deepLink(from: $0, openedURL: url) }
        if let url {
            if served == nil {
                log(.info, "Delivering the locally parsed link for \(url.absoluteString).")
            }
            deliver(.found(served ?? Links.localLink(for: url, domains: linkDomains)))
        } else if let served {
            answerDeferred(.found(served))
        } else {
            answerDeferred(answer != nil ? .notFound : .failed(Self.isRetryable(status) ? .network : .invalidResponse))
        }
        if isLaunch {
            launch = .finished
            drainPendingConversions()
            pump()
        }
    }

    func post(
        _ path: String,
        _ body: [String: Any],
        attempt: Int = 1,
        completion: @escaping (_ status: Int, _ json: [String: Any]?, _ retryAfter: TimeInterval?) -> Void
    ) {
        guard let config = configuration else { return completion(400, nil, nil) }
        var outgoing = body
        var baseURL = config.apiBaseURL
        if adConsent != nil {
            refreshAdConsent()
            if path == "v1/sdk/events", let consent = adConsent,
               !consent.allowsAdvertising, consent.revision > acknowledgedAdConsentRevision {
                outgoing["suppressAdDelivery"] = true
                syncAdConsent()
            }
            if let sentConsent = body["adConsent"] as? [String: Any],
               sentConsent["revision"] as? Int64 != adConsent?.revision {
                guard body["consentOnly"] as? Bool != true else { return completion(409, nil, nil) }
                outgoing["adConsent"] = nil
                outgoing["advertisingId"] = nil
                outgoing["trackingEnabled"] = trackingOn && body["trackingEnabled"] as? Bool != false
                outgoing["userId"] = trackingOn ? outgoing["userId"] : nil
            } else if adConsent?.allowsAdvertising == true,
                      path == "v1/sdk/events" || body["adConsent"] != nil,
                      let advertisingAPI {
                baseURL = advertisingAPI
            }
        }
        guard JSONSerialization.isValidJSONObject(outgoing),
              let payload = try? JSONSerialization.data(withJSONObject: outgoing) else {
            log(.error, "Could not encode the POST /\(path) body.")
            return completion(400, nil, nil)
        }
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: config.requestTimeout)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("Bearer \(config.publishableKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ios/\(Appy.sdkVersion)", forHTTPHeaderField: "X-Appy-SDK")
        let generation = trackingGeneration
        transport.send(request) { [weak self] data, response, error in
            self?.queue.async {
                guard let self else { return }
                if generation != self.trackingGeneration && body["trackingEnabled"] as? Bool != false {
                    return completion(0, nil, nil)
                }
                self.finishRequest(path, body, attempt, data, response as? HTTPURLResponse, error, completion)
            }
        }
    }

    private func finishRequest(
        _ path: String,
        _ body: [String: Any],
        _ attempt: Int,
        _ data: Data?,
        _ response: HTTPURLResponse?,
        _ error: Error?,
        _ completion: @escaping (Int, [String: Any]?, TimeInterval?) -> Void
    ) {
        let status = response?.statusCode ?? 0
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let retryAfter = response?.value(forHTTPHeaderField: "Retry-After")
            .flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            .flatMap { $0 >= 0 ? $0 : nil }
        if !(200...299).contains(status) {
            let details = json?["error"] as? [String: Any]
            let reason = status == 0
                ? error?.localizedDescription ?? "no response"
                : "HTTP \(status) \(details?["code"] as? String ?? ""): \(details?["message"] as? String ?? "")"
            log(status == 0 ? .warning : .error, "POST /\(path) failed: \(reason)")
        }
        guard Self.isRetryable(status), attempt < Self.maximumAttempts, (retryAfter ?? 0) <= Self.maximumInlineRetryAfter else {
            return completion(status, json, retryAfter)
        }
        let delay = max(retryAfter ?? 0, pow(2, Double(attempt - 1)) * Double.random(in: 1...1.1))
        log(.info, "Retrying POST /\(path) in \(String(format: "%.1f", delay)) s.")
        let generation = trackingGeneration
        after(delay) { [weak self] in
            guard let self else { return }
            if generation != self.trackingGeneration { return completion(0, nil, nil) }
            // A link resolved while disabled must never replay a denial after opt-in.
            if body["trackingEnabled"] as? Bool == false && self.trackingOn {
                return completion(0, nil, nil)
            }
            self.post(path, body, attempt: attempt + 1, completion: completion)
        }
    }
}
