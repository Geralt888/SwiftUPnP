//
//  DIDLLiteHelper.swift
//  SwiftUPnP
//

import Foundation

public enum DIDLLiteHelper {
    /// Escapes XML special characters (`&`, `<`, `>`, `"`, `'`) for safe inclusion in DIDL-Lite metadata.
    public static func escapeXML(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&":
                result.append("&amp;")
            case "<":
                result.append("&lt;")
            case ">":
                result.append("&gt;")
            case "\"":
                result.append("&quot;")
            case "'":
                result.append("&apos;")
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Builds a valid DIDL-Lite video item XML payload with strict XML entity escaping.
    public static func makeVideoMetadata(
        title: String,
        streamURL: URL,
        protocolInfo: String = "http-get:*:video/*:*"
    ) -> String {
        makeVideoMetadata(
            title: title,
            streamURLString: streamURL.absoluteString,
            protocolInfo: protocolInfo
        )
    }

    public static func makeVideoMetadata(
        title: String,
        streamURLString: String,
        protocolInfo: String = "http-get:*:video/*:*"
    ) -> String {
        let escapedTitle = escapeXML(title)
        let escapedURL = escapeXML(streamURLString)
        let escapedProtocolInfo = escapeXML(protocolInfo)
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="1" parentID="0" restricted="1"><dc:title>\(escapedTitle)</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo="\(escapedProtocolInfo)">\(escapedURL)</res></item></DIDL-Lite>
        """
    }
}
