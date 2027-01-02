// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import Foundation

/// Resolve Sylphy's IPv4 Bonjour advertisements on the main run loop.
/// Only addresses and expected node names go to the native dialer.
@MainActor
final class SylphyDiscovery: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [String: NetService] = [:]
    private var resolved: [String: (name: String, addresses: [String])] = [:]
    private var failed = false

    func endpoints(excluding localName: String) async throws -> [[String: String]] {
        browser.delegate = self
        browser.searchForServices(ofType: "_sylphy._tcp.", inDomain: "local.")
        defer {
            browser.stop()
            for service in services.values { service.stop() }
        }

        let deadline = ContinuousClock.now + .seconds(10)
        while .now < deadline, !failed {
            try await Task.sleep(for: .milliseconds(200))
            let peers = resolved.values.filter { $0.name != localName }.sorted { $0.name < $1.name }
            let destinations = peers.flatMap { peer in
                peer.addresses.map { ["node": peer.name, "url": $0] }
            }
            if !destinations.isEmpty { return destinations }
        }
        throw SylphyError("No Sylphy server found. Allow Local Network access and check that the server advertises on this network, or enter an endpoint.")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard services.count < 64, services[service.name] == nil else { return }
        services[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.removeValue(forKey: service.name)?.stop()
        resolved.removeValue(forKey: service.name)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        failed = true
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard services[service.name] === service, let record = service.txtRecordData(),
              let bytes = NetService.dictionary(fromTXTRecord: record)["node"],
              let name = String(data: bytes, encoding: .utf8), SylphySettings.validName(name),
              (1...65535).contains(service.port) else { return }
        let addresses: [String] = (service.addresses ?? []).prefix(16).compactMap { data in
            guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
            let address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard address.sin_family == AF_INET else { return nil }
            let octets = withUnsafeBytes(of: address.sin_addr) { Array($0) }
            guard octets[0] != 0, octets[0] != 127, octets[0] < 224 else { return nil }
            let ip = octets.map(String.init).joined(separator: ".")
            return "ws://\(ip):\(service.port)/sylphy"
        }
        resolved[service.name] = (name, addresses.sorted())
    }
}
#endif
