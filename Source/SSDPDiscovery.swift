//
//  SSDPDiscovery.swift
//
//  Copyright (c) 2023 Katoemba Software, (https://rigelian.net/)
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//
//  Created by Berrie Kremers on 03/03/2022.
//

import Foundation
import os.log

public enum UPnPError: Error, Equatable, LocalizedError {
    case alreadyConnected
    case networkingError(String)
    case httpError(statusCode: Int, action: String, body: String?)
    case invalidResponse(action: String)

    public var errorDescription: String? {
        switch self {
        case .alreadyConnected:
            return "UPnP discovery is already active."
        case let .networkingError(message):
            return message
        case let .httpError(statusCode, action, body):
            if let body, !body.isEmpty {
                return "UPnP \(action) failed with HTTP \(statusCode): \(body)"
            }
            return "UPnP \(action) failed with HTTP \(statusCode)."
        case let .invalidResponse(action):
            return "UPnP \(action) returned a non-HTTP response."
        }
    }
}

enum SSDPMessageType: String {
    case searchResponse
    case availableNotification
    case updateNotification
    case unavailableNotification
}

class SSDPDiscovery: NSObject {
    let multicastGroupAddress = "239.255.255.250"
    let multicastUDPPort: UInt16 = 1900
    var types = [String]()
    weak var registry: UPnPRegistry?
    var usesExplicitRegistry = false
    var onDiscoveryError: ((Error) -> Void)?

    func searchRequestData(forType type: String) -> Data? {
        ["M-SEARCH * HTTP/1.1",
         "HOST: \(multicastGroupAddress):\(multicastUDPPort)",
         "MAN: \"ssdp:discover\"",
         "ST: \(type)",
         "MX: 5",
         "USER-AGENT: \(UserAgentGenerator().UAString)\r\n\r\n"].joined(separator: "\r\n").data(using: .utf8)
    }

    func handleSSDPMessage(_ messageType: SSDPMessageType, headers: [String: String]) {
        if let usnRawValue = headers["usn"] {
            let usnComponents = usnRawValue.components(separatedBy: "::")
            if usnComponents.count == 2,
               let locationString = headers["location"],
               let locationURL = URL(string: locationString)
            {
                let uuid = usnComponents[0]
                let deviceId = usnComponents[1]
                /// NT = Notification Type - SSDP discovered from device advertisements
                /// ST = Search Target - SSDP discovered as a result of using M-SEARCH requests

                if let ssdpType = (headers["st"] != nil ? headers["st"] : headers["nt"]), types.contains(ssdpType) {
                    let targetRegistry: UPnPRegistry? = usesExplicitRegistry ? registry : UPnPRegistry.shared
                    guard let targetRegistry else { return }
                    if messageType == .unavailableNotification {
                        Task { [weak targetRegistry] in
                            await targetRegistry?.remove(UPnPDevice(uuid: uuid, deviceId: deviceId, deviceType: ssdpType, url: locationURL, lastSeen: Date()))
                        }
                    } else {
                        Task { [weak targetRegistry] in
                            await targetRegistry?.add(UPnPDevice(uuid: uuid, deviceId: deviceId, deviceType: ssdpType, url: locationURL, lastSeen: Date()))
                        }
                    }
                }
            }
        }
    }

    func processData(_ data: Data) {
        if let message = String(data: data, encoding: .utf8) {
            var httpMethodLine: String?
            var headers = [String: String]()

            message.enumerateLines(invoking: { line, _ in
                let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if httpMethodLine == nil {
                    if !trimmedLine.isEmpty {
                        httpMethodLine = trimmedLine
                    }
                } else if let colonIndex = trimmedLine.firstIndex(of: ":") {
                    let key = trimmedLine[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
                    let valueStart = trimmedLine.index(after: colonIndex)
                    let value = trimmedLine[valueStart...].trimmingCharacters(in: .whitespaces)
                    if !key.isEmpty {
                        headers[key] = value
                    }
                }
            })

            if let httpMethodLine {
                let nts = headers["nts"]
                switch (httpMethodLine, nts) {
                case ("HTTP/1.1 200 OK", _):
                    handleSSDPMessage(.searchResponse, headers: headers)
                case let ("NOTIFY * HTTP/1.1", .some(notificationType)) where notificationType == "ssdp:alive":
                    handleSSDPMessage(.availableNotification, headers: headers)
                case let ("NOTIFY * HTTP/1.1", .some(notificationType)) where notificationType == "ssdp:update":
                    handleSSDPMessage(.updateNotification, headers: headers)
                case let ("NOTIFY * HTTP/1.1", .some(notificationType)) where notificationType == "ssdp:byebye":
                    headers["location"] = headers["host"] // byebye messages don't have a location
                    handleSSDPMessage(.unavailableNotification, headers: headers)
                default:
                    return
                }
            }
        }
    }
}
