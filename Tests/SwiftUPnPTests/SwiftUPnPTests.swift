//
//  SwiftUPnPTests.swift
//  SwiftUPnPTests
//

import Combine
import Darwin
import Foundation
@testable import SwiftUPnP
import XCTest

private final class StubURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lastRequest = request
        guard let handler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SwiftUPnPTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.requestHandler = nil
        StubURLProtocol.lastRequest = nil
        super.tearDown()
    }

    // MARK: - 1. Base URL port safety (omitted default :80 / :443)

    func testMakeBaseURLSupportsOmittedDefaultPortsAndExplicitPorts() {
        let httpDefaultPort = URL(string: "http://192.168.31.132/description.xml")!
        XCTAssertEqual(UPnPRegistry.makeBaseURL(from: httpDefaultPort)?.absoluteString, "http://192.168.31.132")

        let httpsDefaultPort = URL(string: "https://tv.local/desc/root.xml")!
        XCTAssertEqual(UPnPRegistry.makeBaseURL(from: httpsDefaultPort)?.absoluteString, "https://tv.local")

        let explicitPort = URL(string: "http://192.168.31.132:1631/desc.xml")!
        XCTAssertEqual(UPnPRegistry.makeBaseURL(from: explicitPort)?.absoluteString, "http://192.168.31.132:1631")

        let relativeURL = URL(string: "/desc.xml")!
        XCTAssertNil(UPnPRegistry.makeBaseURL(from: relativeURL))
    }

    func testTypedServiceDoesNotCrashWhenDeviceURLOmitsPort() {
        let registry = UPnPRegistry(types: ["urn:schemas-upnp-org:service:AVTransport:1"])
        let device = UPnPDevice(
            uuid: "uuid:test-default-port",
            deviceId: "urn:schemas-upnp-org:service:AVTransport:1",
            deviceType: "urn:schemas-upnp-org:service:AVTransport:1",
            url: URL(string: "http://192.168.1.50/description.xml")!,
            lastSeen: Date()
        )
        let serviceDef = Service(
            serviceType: "urn:schemas-upnp-org:service:AVTransport:1",
            serviceId: "urn:upnp-org:serviceId:AVTransport",
            SCPDURL: "/AVTransport/scpd.xml",
            controlURL: "/AVTransport/control.xml",
            eventSubURL: "/AVTransport/event.xml"
        )
        device.deviceDefinition = UPnPDeviceDefinition(
            specVersion: SpecVersion(major: 1, minor: 0),
            device: Device(
                deviceType: "urn:schemas-upnp-org:device:MediaRenderer:1",
                friendlyName: "Living Room TV",
                manufacturer: "Vendor",
                manufacturerURL: nil,
                modelDescription: nil,
                modelName: "TV",
                modelNumber: nil,
                modelURL: nil,
                serialNumber: nil,
                UDN: "uuid:test-default-port",
                UPC: nil,
                iconList: nil,
                serviceList: ServiceList(service: [serviceDef]),
                presentationURL: nil
            )
        )

        let service = registry.typedService(device: device, serviceUrn: "urn:schemas-upnp-org:service:AVTransport:1")
        XCTAssertTrue(service is AVTransport1Service)
        XCTAssertEqual(service?.controlUrl.absoluteString, "http://192.168.1.50/AVTransport/control.xml")
        XCTAssertEqual(service?.scpdUrl.absoluteString, "http://192.168.1.50/AVTransport/scpd.xml")
    }

    // MARK: - 2. Valid macOS User-Agent formatting

    func testUserAgentGeneratorProducesValidMacOSVersion() {
        let formatted = UserAgentGenerator.formatMacOSVersion(
            OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 1)
        )
        XCTAssertEqual(formatted, "macOS/15.2.1")

        #if os(macOS)
        let ua = UserAgentGenerator().UAString
        XCTAssertFalse(ua.contains("OperatingSystemVersion"), "UA must not include Swift struct description: \(ua)")
        XCTAssertTrue(ua.contains("macOS/"), "macOS UA must contain macOS/<major>.<minor>.<patch>: \(ua)")
        XCTAssertTrue(ua.contains("Darwin/"), "macOS UA must contain Darwin version: \(ua)")
        #endif
    }

    // MARK: - 3. Physical IPv4 interface filter (avoids VPN / Docker / bridges / Fake-IP)

    func testNetworkInterfaceFilterExcludesVirtualAndFakeIPInterfaces() {
        let activePhysicalFlags = UInt32(IFF_UP | IFF_MULTICAST | IFF_RUNNING)
        let candidates: [SSDPNetworkInterface] = [
            SSDPNetworkInterface(name: "en0", address: "192.168.31.110", interfaceIndex: 14, flags: activePhysicalFlags),
            SSDPNetworkInterface(name: "en1", address: "10.0.0.42", interfaceIndex: 15, flags: activePhysicalFlags),
            SSDPNetworkInterface(name: "en0", address: "192.168.31.110", interfaceIndex: 14, flags: activePhysicalFlags), // duplicate
            SSDPNetworkInterface(name: "lo0", address: "127.0.0.1", interfaceIndex: 1, flags: activePhysicalFlags | UInt32(IFF_LOOPBACK)),
            SSDPNetworkInterface(name: "utun5", address: "198.18.0.1", interfaceIndex: 20, flags: activePhysicalFlags | UInt32(IFF_POINTOPOINT)),
            SSDPNetworkInterface(name: "utun3", address: "10.8.0.2", interfaceIndex: 19, flags: activePhysicalFlags),
            SSDPNetworkInterface(name: "bridge100", address: "192.168.64.1", interfaceIndex: 21, flags: activePhysicalFlags),
            SSDPNetworkInterface(name: "docker0", address: "172.17.0.1", interfaceIndex: 22, flags: activePhysicalFlags),
            SSDPNetworkInterface(name: "awdl0", address: "192.168.2.5", interfaceIndex: 23, flags: activePhysicalFlags),
            SSDPNetworkInterface(name: "en2", address: "198.18.0.1", interfaceIndex: 24, flags: activePhysicalFlags), // Fake-IP subnet
            SSDPNetworkInterface(name: "en3", address: "169.254.12.34", interfaceIndex: 25, flags: activePhysicalFlags), // link-local
            SSDPNetworkInterface(name: "en4", address: "192.168.31.200", interfaceIndex: 26, flags: UInt32(IFF_UP | IFF_RUNNING)), // missing IFF_MULTICAST
        ]

        let filtered = SSDPNetworkInterfaceFilter.filter(candidates)
        XCTAssertEqual(filtered.map(\.name), ["en0", "en1"])
        XCTAssertEqual(filtered.map(\.address), ["192.168.31.110", "10.0.0.42"])
    }

    // MARK: - 4. DIDL-Lite XML entity escaping

    func testDIDLLiteEscapesAllXMLSpecialCharacters() {
        let title = #"Tom & Jerry <Episode 1> "Pilot" 'HD'"#
        let streamURL = URL(string: "https://emby.example.com/emby/videos/42/original.mp4?DeviceId=mac&MediaSourceId=ms1&PlaySessionId=ps1&api_key=secret")!

        let metadata = DIDLLiteHelper.makeVideoMetadata(title: title, streamURL: streamURL)

        XCTAssertTrue(metadata.contains("<dc:title>Tom &amp; Jerry &lt;Episode 1&gt; &quot;Pilot&quot; &apos;HD&apos;</dc:title>"))
        XCTAssertTrue(metadata.contains("https://emby.example.com/emby/videos/42/original.mp4?DeviceId=mac&amp;MediaSourceId=ms1&amp;PlaySessionId=ps1&amp;api_key=secret"))

        // Verify the generated XML parses cleanly with Foundation XMLParser.
        let parser = XMLParser(data: Data(metadata.utf8))
        XCTAssertTrue(parser.parse(), "DIDL-Lite XML must be well-formed: \(parser.parserError?.localizedDescription ?? "unknown")")
    }

    // MARK: - 5. UPnPService.post HTTP 2xx validation & UTF-8 Content-Length

    func testUPnPServicePostAccepts2xxAndRejectsSOAPFault500() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let stubSession = URLSession(configuration: config)

        let device = UPnPDevice(
            uuid: "uuid:tv",
            deviceId: "urn:schemas-upnp-org:service:AVTransport:1",
            deviceType: "urn:schemas-upnp-org:service:AVTransport:1",
            url: URL(string: "http://192.168.1.99:1631/desc.xml")!,
            lastSeen: Date()
        )
        let controlURL = URL(string: "http://192.168.1.99:1631/AVTransport/control.xml")!
        let scpdURL = URL(string: "http://192.168.1.99:1631/AVTransport/scpd.xml")!
        let emptyEvents = Empty<(String, Data), Never>().eraseToAnyPublisher()
        let service = AVTransport1Service(
            device: device,
            controlUrl: controlURL,
            scpdUrl: scpdURL,
            eventUrl: nil,
            serviceType: "urn:schemas-upnp-org:service:AVTransport:1",
            serviceId: "urn:upnp-org:serviceId:AVTransport",
            eventPublisher: emptyEvents,
            eventCallbackUrl: nil,
            urlSession: stubSession
        )

        // 200 OK with multibyte CJK title should succeed and report exact UTF-8 byte length.
        StubURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data("<s:Envelope/>".utf8))
        }
        let cjkMetadata = DIDLLiteHelper.makeVideoMetadata(
            title: "沙丘2：简体中文测试 & 4K",
            streamURL: URL(string: "https://emby.example.com/v/1?a=1&b=2")!
        )
        try await service.setAVTransportURI(instanceID: 0, currentURI: "https://emby.example.com/v/1?a=1&b=2", currentURIMetaData: cjkMetadata)

        if let body = StubURLProtocol.lastRequest?.httpBody,
           let contentLengthHeader = StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Content-Length") {
            XCTAssertEqual(contentLengthHeader, "\(body.count)", "Content-Length must equal UTF-8 byte count")
        }

        // 500 SOAP Fault must throw UPnPError.httpError instead of silently succeeding.
        let soapFaultXML = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
          <s:Body>
            <s:Fault>
              <faultcode>s:Client</faultcode>
              <faultstring>UPnPError</faultstring>
              <detail>
                <UPnPError xmlns="urn:schemas-upnp-org:control-1-0">
                  <errorCode>716</errorCode>
                  <errorDescription>Resource not found</errorDescription>
                </UPnPError>
              </detail>
            </s:Fault>
          </s:Body>
        </s:Envelope>
        """
        StubURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(soapFaultXML.utf8))
        }

        do {
            try await service.play(instanceID: 0, speed: .one)
            XCTFail("Expected HTTP 500 SOAP Fault to throw")
        } catch let error as UPnPError {
            guard case let .httpError(statusCode, action, body) = error else {
                return XCTFail("Unexpected UPnPError case: \(error)")
            }
            XCTAssertEqual(statusCode, 500)
            XCTAssertEqual(action, "Play")
            XCTAssertEqual(body, "716 Resource not found")
        }
    }

    // MARK: - 6. EHOSTUNREACH (65) classifier & dual-callback forwarding

    func testEHOSTUNREACHClassifierAndDualCallbacks() {
        let directPOSIX = NSError(domain: NSPOSIXErrorDomain, code: Int(EHOSTUNREACH), userInfo: nil)
        let wrappedError = NSError(
            domain: "CocoaAsyncSocketErrorDomain",
            code: 1,
            userInfo: [NSUnderlyingErrorKey: directPOSIX]
        )
        let unrelatedError = NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED), userInfo: nil)

        XCTAssertTrue(SSDPLocalNetworkErrorClassifier.isHostUnreachable(directPOSIX))
        XCTAssertTrue(SSDPLocalNetworkErrorClassifier.isHostUnreachable(wrappedError))
        XCTAssertTrue(SSDPLocalNetworkErrorClassifier.isHostUnreachable(POSIXError(.EHOSTUNREACH)))
        XCTAssertFalse(SSDPLocalNetworkErrorClassifier.isHostUnreachable(unrelatedError))
        XCTAssertFalse(SSDPLocalNetworkErrorClassifier.isHostUnreachable(nil))

        let discovery = SSDPCocoaAsyncSocketDiscovery(interfaceProvider: { [] })
        var receivedErrors: [Error] = []
        discovery.onDiscoveryError = { error in
            receivedErrors.append(error)
        }

        discovery.handleSocketSendFailure(nil, error: directPOSIX)
        discovery.handleSocketClosed(nil, error: wrappedError)

        XCTAssertEqual(receivedErrors.count, 2)
        XCTAssertTrue(receivedErrors.allSatisfy { SSDPLocalNetworkErrorClassifier.isHostUnreachable($0) })
    }
}
