//
//  SSDPCocoaAsyncSocketDiscovery.swift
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

import CocoaAsyncSocket
import Combine
import Darwin
import Foundation
import os.log

class SSDPCocoaAsyncSocketDiscovery: SSDPDiscovery {
    private struct SenderSocketEntry {
        let interface: SSDPNetworkInterface
        let socket: GCDAsyncUdpSocket
    }

    private static let multicastTTL: UInt8 = 4

    private var listenerSocket: GCDAsyncUdpSocket?
    private var senderSockets: [SenderSocketEntry] = []
    private var isStopping = false
    private let interfaceProvider: () -> [SSDPNetworkInterface]
    private let listenerPort: UInt16?

    init(interfaceProvider: @escaping () -> [SSDPNetworkInterface] = SSDPNetworkInterfaceFilter.activePhysicalIPv4Interfaces,
         listenerPort: UInt16? = nil)
    {
        self.interfaceProvider = interfaceProvider
        self.listenerPort = listenerPort
        super.init()
    }

    deinit {
        stopDiscovery()
    }

    var activeSenderSocketCount: Int {
        senderSockets.count
    }

    var hasActiveListenerSocket: Bool {
        listenerSocket != nil
    }

    var activeListenerSocketForTesting: GCDAsyncUdpSocket? {
        listenerSocket
    }

    func startDiscovery(forTypes types: [String]) throws {
        guard listenerSocket == nil, senderSockets.isEmpty else { throw UPnPError.alreadyConnected }

        isStopping = false
        let physicalInterfaces = interfaceProvider()

        let listener = GCDAsyncUdpSocket(delegate: self, delegateQueue: DispatchQueue.main)
        listener.setIPv4Enabled(true)
        listener.setIPv6Enabled(false)

        do {
            try listener.enableReusePort(true)
            try listener.enableBroadcast(true)
            try listener.bind(toPort: listenerPort ?? multicastUDPPort)

            if physicalInterfaces.isEmpty {
                do {
                    try listener.joinMulticastGroup(multicastGroupAddress)
                } catch {
                    Logger.swiftUPnP.error("SSDP listener fallback joinMulticastGroup failed: \(error.localizedDescription)")
                    onDiscoveryError?(error)
                }
            } else {
                var joinedAny = false
                for iface in physicalInterfaces {
                    do {
                        try listener.joinMulticastGroup(multicastGroupAddress, onInterface: iface.name)
                        joinedAny = true
                    } catch {
                        Logger.swiftUPnP.error("SSDP joinMulticastGroup failed on \(iface.name) (\(iface.address)): \(error.localizedDescription)")
                        onDiscoveryError?(error)
                    }
                }
                if !joinedAny {
                    do {
                        try listener.joinMulticastGroup(multicastGroupAddress)
                    } catch {
                        Logger.swiftUPnP.error("SSDP listener default joinMulticastGroup failed: \(error.localizedDescription)")
                        onDiscoveryError?(error)
                    }
                }
            }

            try listener.beginReceiving()
        } catch {
            listener.setDelegate(nil)
            listener.close()
            throw error
        }

        var createdSenders: [SenderSocketEntry] = []
        for iface in physicalInterfaces {
            if let sender = makeBoundSenderSocket(for: iface) {
                createdSenders.append(SenderSocketEntry(interface: iface, socket: sender))
            }
        }

        self.types = types
        listenerSocket = listener
        senderSockets = createdSenders
    }

    func stopDiscovery() {
        isStopping = true
        let listenerToClose = listenerSocket
        let sendersToClose = senderSockets
        listenerSocket = nil
        senderSockets.removeAll(keepingCapacity: false)
        types = []

        listenerToClose?.setDelegate(nil)
        listenerToClose?.close()
        for entry in sendersToClose {
            entry.socket.setDelegate(nil)
            entry.socket.close()
        }
        isStopping = false
    }

    func searchRequest() {
        let targets: [GCDAsyncUdpSocket]
        if !senderSockets.isEmpty {
            targets = senderSockets.map(\.socket)
        } else if let listenerSocket {
            targets = [listenerSocket]
        } else {
            return
        }

        for type in types {
            guard let data = searchRequestData(forType: type) else { continue }
            for socket in targets {
                socket.send(data, toHost: multicastGroupAddress, port: multicastUDPPort, withTimeout: 3, tag: type.hashValue)
            }
        }
    }

    // MARK: - Per-interface sender socket

    private func makeBoundSenderSocket(for iface: SSDPNetworkInterface) -> GCDAsyncUdpSocket? {
        let sender = GCDAsyncUdpSocket(delegate: self, delegateQueue: DispatchQueue.main)
        sender.setIPv4Enabled(true)
        sender.setIPv6Enabled(false)

        do {
            try sender.bind(toPort: 0, interface: iface.address)
            configureMulticastOptions(on: sender, interface: iface)
            try sender.beginReceiving()
            return sender
        } catch {
            Logger.swiftUPnP.error("SSDP sender creation failed on \(iface.name) (\(iface.address)): \(error.localizedDescription)")
            sender.setDelegate(nil)
            sender.close()
            onDiscoveryError?(error)
            return nil
        }
    }

    private func configureMulticastOptions(on socket: GCDAsyncUdpSocket, interface iface: SSDPNetworkInterface) {
        socket.perform {
            let fd = socket.socket4FD()
            guard fd >= 0 else { return }

            var interfaceAddress = in_addr()
            if inet_pton(AF_INET, iface.address, &interfaceAddress) == 1 {
                let rc = setsockopt(
                    fd,
                    IPPROTO_IP,
                    IP_MULTICAST_IF,
                    &interfaceAddress,
                    socklen_t(MemoryLayout<in_addr>.size)
                )
                if rc != 0 {
                    Logger.swiftUPnP.error("setsockopt(IP_MULTICAST_IF) failed on \(iface.name): errno=\(errno)")
                }
            }

            if iface.interfaceIndex > 0 {
                var ifIndex = iface.interfaceIndex
                let rc = setsockopt(
                    fd,
                    IPPROTO_IP,
                    IP_BOUND_IF,
                    &ifIndex,
                    socklen_t(MemoryLayout<UInt32>.size)
                )
                if rc != 0 {
                    Logger.swiftUPnP.error("setsockopt(IP_BOUND_IF) failed on \(iface.name) idx=\(iface.interfaceIndex): errno=\(errno)")
                }
            }

            var ttl: UInt8 = Self.multicastTTL
            let ttlResult = setsockopt(
                fd,
                IPPROTO_IP,
                IP_MULTICAST_TTL,
                &ttl,
                socklen_t(MemoryLayout<UInt8>.size)
            )
            if ttlResult != 0 {
                var ttlInt = Int32(Self.multicastTTL)
                let fallbackResult = setsockopt(
                    fd,
                    IPPROTO_IP,
                    IP_MULTICAST_TTL,
                    &ttlInt,
                    socklen_t(MemoryLayout<Int32>.size)
                )
                if fallbackResult != 0 {
                    Logger.swiftUPnP.error("setsockopt(IP_MULTICAST_TTL) failed on \(iface.name): errno=\(errno)")
                }
            }
        }
    }

    // MARK: - Testable delegate helpers

    func handleSocketSendFailure(_ sock: GCDAsyncUdpSocket?, error: Error?) {
        guard !isStopping else { return }
        if let error {
            if SSDPLocalNetworkErrorClassifier.isHostUnreachable(error) {
                Logger.swiftUPnP.warning("SSDP didNotSendDataWithTag encountered EHOSTUNREACH(65): \(error.localizedDescription)")
            } else {
                Logger.swiftUPnP.error("SSDP didNotSendDataWithTag error: \(error.localizedDescription)")
            }
            onDiscoveryError?(error)
        }
        // Datagram send failures (e.g. macOS 15 LNP EHOSTUNREACH(65)) do not close the UDP socket.
        // Keep listenerSocket and senderSockets owned and active so periodic M-SEARCH retries and
        // passive SSDP NOTIFY reception continue working, and stopDiscovery() can close every
        // socket cleanly. Only detach if the socket has actually closed.
        if let sock, sock.isClosed() {
            detachClosedSocket(sock)
        }
    }

    func handleSocketClosed(_ sock: GCDAsyncUdpSocket?, error: Error?) {
        guard !isStopping else { return }
        if let error {
            if SSDPLocalNetworkErrorClassifier.isHostUnreachable(error) {
                Logger.swiftUPnP.warning("SSDP udpSocketDidClose encountered EHOSTUNREACH(65): \(error.localizedDescription)")
            } else {
                Logger.swiftUPnP.error("SSDP udpSocketDidClose error: \(error.localizedDescription)")
            }
            onDiscoveryError?(error)
        }

        guard let sock else { return }
        detachClosedSocket(sock)
    }

    private func detachClosedSocket(_ sock: GCDAsyncUdpSocket) {
        sock.setDelegate(nil)
        if !sock.isClosed() {
            sock.close()
        }
        if sock === listenerSocket {
            listenerSocket = nil
        } else {
            senderSockets.removeAll { $0.socket === sock }
        }
    }
}

extension SSDPCocoaAsyncSocketDiscovery: GCDAsyncUdpSocketDelegate {
    public func udpSocket(_ sock: GCDAsyncUdpSocket, didNotSendDataWithTag _: Int, dueToError error: Error?) {
        handleSocketSendFailure(sock, error: error)
    }

    public func udpSocketDidClose(_ sock: GCDAsyncUdpSocket, withError error: Error?) {
        handleSocketClosed(sock, error: error)
    }

    public func udpSocket(_: GCDAsyncUdpSocket, didReceive data: Data, fromAddress _: Data, withFilterContext _: Any?) {
        processData(data)
    }
}
