import Foundation

/// SSTP メソッドを受け取り SHIORI ブリッジへ振り分けるディスパッチャ
public enum SSTPDispatcher {
    private static let passThruPrefix = "x-sstp-passthru-"
    private static let maxPayloadBytes = 1024 * 1024

    /// SSTP リクエストを処理して応答文字列を返す。
    /// securityLocalOnly: 外部サーバ経路のローカル限定ポリシー。nil の場合は環境変数
    /// OURIN_SSTP_LOCAL_ONLY に従う（既定: 制限なし）。
    public static func dispatch(request: SSTPRequest, securityLocalOnly: Bool? = nil) -> String {
        dispatch(
            request: request,
            securityLocalOnly: securityLocalOnly,
            host: LiveSstpDispatcherHost.live,
            bridge: ShioriBridgeContext.shared
        )
    }

    /// 外部SSTP受信口からのリクエストを処理する。
    /// localhost 由来でも外部アプリ/他ゴースト経由なので、SHIORI へは external として渡す。
    static func dispatchExternal(request: SSTPRequest, securityLocalOnly: Bool? = nil, origin: String? = nil) -> String {
        dispatchExternal(
            request: request,
            securityLocalOnly: securityLocalOnly,
            origin: origin,
            host: LiveSstpDispatcherHost.live,
            bridge: ShioriBridgeContext.shared
        )
    }

    /// テスト用: SHIORI ブリッジを明示的に注入する内部入口。host は実運用(.live)を使う。
    /// 各テストは fresh な ShioriBridgeContext を渡し、global な .shared へ触れない。
    static func dispatch(request: SSTPRequest, securityLocalOnly: Bool? = nil, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry = LiveSstpRoutingRegistry.live, breakPolicy: SstpBreakPolicy = LiveSstpBreakPolicy.live) -> String {
        dispatch(
            request: request,
            securityLocalOnly: securityLocalOnly,
            host: LiveSstpDispatcherHost.live,
            bridge: bridge,
            routingRegistry: routingRegistry,
            breakPolicy: breakPolicy
        )
    }

    /// テスト用: origin と bridge を明示的に注入する外部受信口エントリ。
    static func dispatchExternal(request: SSTPRequest, securityLocalOnly: Bool? = nil, origin: String? = nil, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry = LiveSstpRoutingRegistry.live, breakPolicy: SstpBreakPolicy = LiveSstpBreakPolicy.live) -> String {
        dispatchExternal(
            request: request,
            securityLocalOnly: securityLocalOnly,
            origin: origin,
            host: LiveSstpDispatcherHost.live,
            bridge: bridge,
            routingRegistry: routingRegistry,
            breakPolicy: breakPolicy
        )
    }

    /// テスト用: host と bridge を両方明示的に注入する内部入口。
    static func dispatch(request: SSTPRequest, securityLocalOnly: Bool? = nil, host: SstpDispatcherHost, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry = LiveSstpRoutingRegistry.live, breakPolicy: SstpBreakPolicy = LiveSstpBreakPolicy.live) -> String {
        dispatch(
            request: request,
            securityLocalOnly: securityLocalOnly,
            shioriSecurityContext: nil,
            transportAllowsOwned: true,
            host: host,
            bridge: bridge,
            routingRegistry: routingRegistry,
            breakPolicy: breakPolicy
        )
    }

    static func dispatchExternal(request: SSTPRequest, securityLocalOnly: Bool? = nil, origin: String? = nil, host: SstpDispatcherHost, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry = LiveSstpRoutingRegistry.live, breakPolicy: SstpBreakPolicy = LiveSstpBreakPolicy.live) -> String {
        // loopback TCP/XPC（Originなし）とlocalhost OriginだけOwnedを許可する。
        // 外部HTTP OriginはIDが一致してもSecurityLevelをlocalへ昇格させない。
        let transportAllowsOwned = origin.map(isLocalOrigin)
            ?? true
        return dispatch(
            request: request,
            securityLocalOnly: securityLocalOnly,
            shioriSecurityContext: ShioriSecurityContext.external(origin: origin),
            transportAllowsOwned: transportAllowsOwned,
            host: host,
            bridge: bridge,
            routingRegistry: routingRegistry,
            breakPolicy: breakPolicy
        )
    }

    private static func dispatch(
        request: SSTPRequest,
        securityLocalOnly: Bool?,
        shioriSecurityContext: ShioriSecurityContext?,
        transportAllowsOwned: Bool,
        host: SstpDispatcherHost,
        bridge: ShioriBridge,
        routingRegistry: SstpRoutingRegistry,
        breakPolicy: SstpBreakPolicy = LiveSstpBreakPolicy.live
    ) -> String {
        // SSP 拡張 FINE はリクエスト行が `FINE <subcommand> [SSTP/x.y]` となる
        // （ProcNotifyFINE は FINE 直後のトークンをサブコマンドとして受ける）。
        // SSTPParser は第2トークンを version スロットへ載せるため、SSTP/x.y で
        // 無い場合はそれをサブコマンドとして扱い、応答は既定の SSTP/1.4 で返す。
        var fineSubcommand: String? = nil
        var version = request.version.isEmpty ? "SSTP/1.4" : request.version
        if request.method.uppercased() == "FINE", !isSupportedVersion(version) {
            fineSubcommand = version.trimmingCharacters(in: .whitespacesAndNewlines)
            version = "SSTP/1.4"
        }
        let charset = request.headerValue("Charset") ?? "UTF-8"
        guard isSupportedVersion(version) else {
            return buildResponse(
                version: version,
                status: 505,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        guard requestSize(request) <= maxPayloadBytes else {
            return buildResponse(
                version: version,
                status: 413,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        var request = request
        guard request.prepareRouting(using: routingRegistry) else {
            return buildResponse(version: version, status: 404, charset: charset, script: nil,
                                 data: nil, responseHeaders: collectPassThruHeaders(from: request.headers))
        }
        let id = request.headerValue("ID")
        let isOwned = transportAllowsOwned && (request.route.receiver?.owns(id)
            ?? routingRegistry.matches(id: id, receiverGhostName: request.receiverGhostName))
        let effectiveSecurityContext: ShioriSecurityContext = isOwned
            ? .local
            : (shioriSecurityContext ?? securityContextFromRequest(request))
        let localOnly = securityLocalOnly
            ?? (ProcessInfo.processInfo.environment["OURIN_SSTP_LOCAL_ONLY"] == "1")
        // local-onlyはクライアントがexternalと申告した要求を拒否するポリシー。
        // 外部受信口がSHIORIへ安全側のexternal文脈を付けること自体は拒否しない。
        // 正当に照合できたOwned要求だけは仕様どおりlocalへ昇格して通す。
        if localOnly, !isOwned, resolveSecurityLevel(from: request.headers) == "external" {
            host.notify(.OnSSTPBlacklisting, refs: [
                "ipAddress": request.headerValue("Sender") ?? "ExternalSSTP",
                "securityOrigin": request.headerValue("SecurityOrigin") ?? "security_local_only"
            ], sessionID: request.route.receiver?.sessionID)
            return buildResponse(
                version: version,
                status: 420,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        SstpSessionStore.shared.mergeEntries(request.entry)
        let effectiveNotify = request.options.contains(.notify) && request.method.uppercased() == "SEND"
        let methodName = effectiveNotify ? "NOTIFY" : request.method.uppercased()
        switch methodName {
        case "SEND":
            if let refused = refuseIfMissingSenderAndUserAgent(request: request, version: version, charset: charset) {
                return refused
            }
            return routeToShiori(request: request, method: .send, securityContext: effectiveSecurityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry, breakPolicy: breakPolicy)
        case "NOTIFY":
            if let refused = refuseIfMissingSenderAndUserAgent(request: request, version: version, charset: charset) {
                return refused
            }
            return handleNotify(request, securityContext: effectiveSecurityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry, breakPolicy: breakPolicy)
        case "COMMUNICATE":
            return handleCommunicate(request, securityContext: effectiveSecurityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
        case "EXECUTE":
            return handleExecute(request, securityContext: effectiveSecurityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
        case "GIVE":
            return handleGive(request, securityContext: effectiveSecurityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
        case "INSTALL":
            return handleInstall(request, securityContext: effectiveSecurityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
        case "FINE":
            // SSP 拡張メソッド。ProcNotifyFINE @0x68adf0 相当。
            return handleFine(
                request: request, host: host,
                version: version,
                subcommandFromRequestLine: fineSubcommand,
                securityContext: effectiveSecurityContext,
                isOwned: isOwned
            )
        default:
            return buildResponse(
                version: version,
                status: 501,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
    }

    private enum DispatchMethod {
        case send
        case notify
        case communicate
        case execute
        case give
        case install
    }

    private static func routeToShiori(
        request: SSTPRequest,
        method: DispatchMethod,
        securityContext: ShioriSecurityContext,
        isOwned: Bool,
        host: SstpDispatcherHost,
        bridge: ShioriBridge,
        routingRegistry: SstpRoutingRegistry,
        breakPolicy: SstpBreakPolicy = LiveSstpBreakPolicy.live
    ) -> String {
        let version = request.version.isEmpty ? "SSTP/1.4" : request.version
        let charset = request.headerValue("Charset") ?? "UTF-8"
        let options = request.options
        // SSP PlaySSTP: X-Force-Activate-Me = true|enable|非0 → ウィンドウ前面化。
        if isForceActivateHeader(request.headerValue("X-Force-Activate-Me")) {
            host.apply(SstpUIEffect(.forceActivate, requestHeaders: request.routedHeaders))
        }
        if request.route.receiver == nil, request.receiverGhostName != nil,
           !routingRegistry.hasGhosts() {
            return buildResponse(
                version: version,
                status: 512,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        if request.route.receiver == nil, let receiver = request.receiverGhostName,
           routingRegistry.hasGhosts(),
           !routingRegistry.contains(ghostName: normalizeGhostNameForCompatibility(receiver)) {
            return buildResponse(
                version: version,
                status: 404,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        if options.contains(.nobreak), method == .send || method == .notify,
           breakPolicy.isBusy() {
            // UKADOC SSTP/1.x: nobreak = 「現在実行中のスクリプトを中断せず、終わるまで待つ」。
            // 実行中スクリプトを打ち切らず、busy が解消するまでこの要求を待機させる。
            let breakReferences = sstpBreakReferences(for: request)
            host.notify(.OnSSTPBreak, refs: breakReferences, sessionID: request.route.receiver?.sessionID)
            let didClear = breakPolicy.waitWhileBusy()
            if !didClear {
                // タイムアウト時だけ409を返す。210 Breakは実行中スクリプトを
                // 実際に中断した場合の応答なので、ここでは使用しない。
                host.notify(.OnSSTPBreak, refs: breakReferences, sessionID: request.route.receiver?.sessionID)
                return buildResponse(
                    version: version,
                    status: 409,
                    charset: charset,
                    script: nil,
                    data: nil,
                    responseHeaders: collectPassThruHeaders(from: request.headers)
                )
            }
            // busy が解消した場合は、待機していた要求を通常経路で実行する。
        }
        // Event 無しの SEND は SHIORI を介さず Script ヘッダを直接バルーン再生する（SSTP の基本動作）。
        // IfGhost がある場合は UKADOC の振り分けルールに従う。
        if method == .send, (request.headerValue("Event") ?? "").isEmpty {
            let identity = currentGhostIdentity(routingRegistry: routingRegistry)
            let script = resolveScript(
                forGhost: request.route.receiver?.sakura ?? request.receiverGhostName ?? identity.sakura,
                keroName: request.route.receiver == nil ? identity.kero : request.route.receiver?.kero,
                request: request,
                shioriScript: nil
            )
            var responseScript = script
            if !options.contains(.nodescript) {
                responseScript = playScriptOnGhosts(
                    request: request,
                    shioriScript: nil,
                    securityContext: securityContext,
                    isOwned: isOwned
                ) ?? script
            }
            var responseHeaders = collectPassThruHeaders(from: request.headers)
            if let entryHeader = SstpSessionStore.shared.allEntriesHeaderValue() {
                responseHeaders["Entry"] = entryHeader
            }
            return buildResponse(
                version: version,
                status: 200,
                charset: charset,
                script: responseScript,
                data: nil,
                responseHeaders: responseHeaders
            )
        }

        let refs = extractReferences(from: request)
        let event = resolveEvent(request: request, method: method)
        let shioriHeaders = buildShioriHeaders(
            from: request,
            charset: charset,
            options: options,
            securityContext: securityContext
        )
        if let status = shioriHeaders["Status"] {
            ShioriStatusStore.shared.update(status: status)
        }

        let shioriMethod = method == .notify ? "NOTIFY" : "GET"
        let raw = bridge.handleResponse(
            event: event,
            references: refs,
            headers: shioriHeaders,
            method: shioriMethod
        )
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, method != .notify {
            return buildResponse(
                version: version,
                status: 503,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        let mapped = mapShioriResponse(raw)
        if let statusHeader = mapped.statusHeader {
            ShioriStatusStore.shared.update(status: statusHeader)
        }

        let status: Int
        if method == .notify {
            if let mappedStatus = mapped.status {
                status = convertShioriStatusToSSTP(mappedStatus)
            } else if mapped.valueNotify != nil {
                status = 200
            } else {
                status = 204
            }
        } else {
            status = convertShioriStatusToSSTP(mapped.status ?? 200)
        }

        let scriptForSstp: String?
        if method == .notify {
            scriptForSstp = mapped.valueNotify
        } else if let script = mapped.script, !script.isEmpty {
            scriptForSstp = script
        } else if let value = mapped.value, !value.isEmpty {
            scriptForSstp = value
        } else {
            scriptForSstp = nil
        }

        // Respect ScriptOption from SHIORI response (e.g., nodescript)
        let responseScriptOption = mapped.responseHeaders["ScriptOption"]?.lowercased() ?? ""
        let scriptOptionTokens: Set<String> = Set(responseScriptOption
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty })

        // nodescript はバルーン再生のみ抑止する。応答の Script ヘッダや
        // イベント処理（SHIORI送出）には影響しない（UKADOC spec_sstp）
        let suppressBalloon = options.contains(.nodescript) || scriptOptionTokens.contains("nodescript")
        let identity = currentGhostIdentity(routingRegistry: routingRegistry)
        let finalScript = resolveScript(
            forGhost: request.route.receiver?.sakura ?? request.receiverGhostName ?? identity.sakura,
            keroName: request.route.receiver == nil ? identity.kero : request.route.receiver?.kero,
            request: request,
            shioriScript: scriptForSstp
        )
        var responseScript = finalScript
        if !suppressBalloon {
            if method == .notify {
                // NOTIFY 由来の ValueNotify スクリプトは通知系再生（runNotifyScript）でバルーンに適用する。
                // 可視テキストを含まない場合は現バルーンを保持してコマンドのみ適用（UKADOC ValueNotify サブセット）。
                if let script = scriptForSstp,
                   !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    responseScript = playScriptOnGhosts(
                        request: request,
                        shioriScript: script,
                        notify: true,
                        scriptOptions: scriptOptionTokens,
                        securityContext: securityContext,
                        isOwned: isOwned
                    ) ?? finalScript
                }
            } else {
                responseScript = playScriptOnGhosts(
                    request: request,
                    shioriScript: scriptForSstp,
                    notify: false,
                    scriptOptions: scriptOptionTokens,
                    securityContext: securityContext,
                    isOwned: isOwned
                ) ?? finalScript
            }
        }

        let data = mapped.data
        var responseHeaders = collectPassThruHeaders(from: request.headers)
        responseHeaders.merge(mapped.responseHeaders) { _, rhs in rhs }
        // Optionally advertise ukatec compatibility to callers
        if responseHeaders["X-UKATEC-Spec"] == nil {
            responseHeaders["X-UKATEC-Spec"] = "1"
        }
        // Apply SSP-compatible side effects from SHIORI headers (Surface/Balloon/BalloonOffset/Icon)
        // 宛先は ReceiverGhostName で解決する（マルチゴースト対応、未指定はプライマリ）。
        // 具体的な UI 操作は SstpDispatcherHost へ型付き効果として委譲し、ここでは解析・検証と
        // 効果生成のみを行う（NSApp/AppDelegate/GhostManager の直接参照を排除）。
        let requestHeaders = request.routedHeaders
        if let surfaceStr = mapped.responseHeaders["Surface"], let surface = Int(surfaceStr) {
            host.apply(SstpUIEffect(.updateSurface(id: surface), requestHeaders: requestHeaders))
        }
        if let balloonName = mapped.responseHeaders["Balloon"], !balloonName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            host.apply(SstpUIEffect(.switchBalloon(name: balloonName), requestHeaders: requestHeaders))
        }
        // Apply BalloonOffset if present: format "x,y"
        if let offsetStr = mapped.responseHeaders["BalloonOffset"], !offsetStr.isEmpty {
            let comps = offsetStr.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if comps.count >= 2 {
                let x = String(comps[0])
                let y = String(comps[1])
                host.apply(SstpUIEffect(.balloonOffset(x: x, y: y, isRelative: false), requestHeaders: requestHeaders))
            }
        }

        // Apply Icon header: set dock/tray icon to specified file under ghost root
        if let iconSpec = mapped.responseHeaders["Icon"], !iconSpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parts = iconSpec.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            let filename = parts.first.map(String.init) ?? iconSpec
            let text = parts.count > 1 ? String(parts[1]) : ""
            host.apply(SstpUIEffect(.setTaskTrayIcon(filename: filename, text: text), requestHeaders: requestHeaders))
        }

        if let entryHeader = SstpSessionStore.shared.allEntriesHeaderValue() {
            responseHeaders["Entry"] = entryHeader
        }
        return buildResponse(
            version: version,
            status: status,
            charset: charset,
            script: responseScript,
            data: data,
            responseHeaders: responseHeaders
        )
    }

    private static func sstpBreakReferences(for request: SSTPRequest) -> [String: String] {
        [
            // Script は Sender ではなく、SSTP要求が中断対象として扱う本文。
            "script": request.headerValue("Script") ?? request.headerValue("Reference0") ?? "",
            // SSTP標準に無い拡張ヘッダが無い場合は本体スコープを既定値にする。
            "scope": request.headerValue("Scope") ?? request.headerValue("Reference1") ?? "0",
            // nobreak の待機開始時点では本文はまだ再生されていないため位置は0。
            "breakPosition": request.headerValue("BreakPosition") ?? request.headerValue("Reference2") ?? "0"
        ]
    }

    private static func handleNotify(_ request: SSTPRequest, securityContext: ShioriSecurityContext, isOwned: Bool, host: SstpDispatcherHost, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry, breakPolicy: SstpBreakPolicy = LiveSstpBreakPolicy.live) -> String {
        routeToShiori(request: request, method: .notify, securityContext: securityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry, breakPolicy: breakPolicy)
    }

    private static func handleCommunicate(_ request: SSTPRequest, securityContext: ShioriSecurityContext, isOwned: Bool, host: SstpDispatcherHost, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry) -> String {
        routeToShiori(request: request, method: .communicate, securityContext: securityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
    }

    private static func handleExecute(_ request: SSTPRequest, securityContext: ShioriSecurityContext, isOwned: Bool, host: SstpDispatcherHost, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry) -> String {
        let charset = request.headerValue("Charset") ?? "UTF-8"
        let version = request.version.isEmpty ? "SSTP/1.4" : request.version
        guard let command = request.headerValue("Command"), !command.isEmpty else {
            return buildResponse(
                version: version,
                status: 400,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        let sender = request.headerValue("Sender") ?? "Ourin"
        let refs = extractReferences(from: request)
        let parsedCommand = parseExecuteCommand(command)
        let commandKey = parsedCommand.name.lowercased()
        // Command[args] 形式なら括弧内を優先。否则は Reference0 以降（Command を Reference0 に載せた後の dropFirst）。
        let commandArgs = parsedCommand.bracketArgs.isEmpty
            ? Array(refs.dropFirst())
            : parsedCommand.bracketArgs

        // UKADOC: EXECUTE MoveAsync is local only, including an event ID
        // supplied by the caller. Use the transport-derived security level.
        if commandKey == "moveasync", securityContext.level != "local" {
            return buildResponse(version: version, status: 420, charset: charset,
                                 script: nil, data: nil, responseHeaders: collectPassThruHeaders(from: request.headers))
        }
        // external 要求（localhost 以外の Origin、Origin: null を含む）には読み取り専用コマンドだけを許す。
        // urlexec / ssfexec / setproperty などは Web ページからの CSRF 的な要求で副作用を起こせるため 420 で拒否する。
        if resolveSecurityLevel(from: request.headers) == "external",
           !externalAllowedExecuteCommands.contains(commandKey) {
            return buildResponse(
                version: version,
                status: 420,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }

        if let commandResponse = handleExtendedExecuteCommand(
            commandKey: commandKey,
            commandArgs: commandArgs,
            sender: sender,
            version: version,
            charset: charset,
            requestHeaders: request.routedHeaders,
            host: host,
            routingRegistry: routingRegistry
        ) {
            return commandResponse
        }

        if commandKey == "setcookie" {
            let name = refs.count > 1 ? refs[1] : request.headerValue("Reference0")
            let value = refs.count > 2 ? refs[2] : request.headerValue("Reference1")
            if let name, let value, !name.isEmpty {
                SstpSessionStore.shared.setCookie(sender: sender, name: name, value: value)
                return buildResponse(
                    version: version,
                    status: 200,
                    charset: charset,
                    script: nil,
                    data: nil,
                    responseHeaders: collectPassThruHeaders(from: request.headers)
                )
            }
            return buildResponse(
                version: version,
                status: 400,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        if commandKey == "getcookie" {
            let name = refs.count > 1 ? refs[1] : request.headerValue("Reference0")
            guard let name, !name.isEmpty else {
                return buildResponse(
                    version: version,
                    status: 400,
                    charset: charset,
                    script: nil,
                    data: nil,
                    responseHeaders: collectPassThruHeaders(from: request.headers)
                )
            }
            let value = SstpSessionStore.shared.getCookie(sender: sender, name: name) ?? ""
            var responseHeaders = collectPassThruHeaders(from: request.headers)
            responseHeaders["Reference0"] = value
            return buildResponse(
                version: version,
                status: 200,
                charset: charset,
                script: nil,
                data: value,
                responseHeaders: responseHeaders
            )
        }
        return routeToShiori(request: request, method: .execute, securityContext: securityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
    }

    /// SecurityLevel が external の EXECUTE で許可する、副作用の無い読み取り専用コマンド。
    /// getproperty はローカルパスなどを返し得るため含めない。
    static let externalAllowedExecuteCommands: Set<String> = [
        "getname", "getghostname", "getnames", "getnamelist",
        "getshellname", "getballoonname",
        "getghostnamelist", "getshellnamelist", "getballoonnamelist",
        "getheadlinenamelist", "getpluginnamelist",
        "getversion", "getshortversion"
    ]

    private static func handleExtendedExecuteCommand(
        commandKey: String,
        commandArgs: [String],
        sender: String,
        version: String,
        charset: String,
        requestHeaders: [String: String],
        host: SstpDispatcherHost,
        routingRegistry: SstpRoutingRegistry
    ) -> String? {
        let property = PropertyManager.shared
        var responseHeaders = collectPassThruHeaders(from: requestHeaders)
        let success: (String?) -> String = { data in
            if let data {
                responseHeaders["Reference0"] = data
            }
            return buildResponse(
                version: version,
                status: 200,
                charset: charset,
                script: nil,
                data: data,
                responseHeaders: responseHeaders
            )
        }
        let badRequest: () -> String = {
            buildResponse(
                version: version,
                status: 400,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: responseHeaders
            )
        }

        switch commandKey {
        case "getname", "getghostname", "getshellname", "getballoonname":
            let sessionID = requestHeaders[SstpGhostTarget.sessionHeader]
            let names = routingRegistry.packageNames(sessionID: sessionID)
            if sessionID != nil && names == nil {
                return buildResponse(version: version, status: 404, charset: charset,
                                     script: nil, data: nil, responseHeaders: responseHeaders)
            }
            let value: String
            switch commandKey {
            case "getname":
                let sakura = names?.sakura ?? property.get("currentghost.sakuraname") ?? ""
                let kero = names?.kero ?? property.get("currentghost.keroname") ?? ""
                value = sakura + "," + kero
            case "getshellname":
                value = names?.shell ?? property.get("currentghost.shelllist.current.name")
                    ?? property.get("currentghost.shell.name") ?? ""
            case "getballoonname":
                value = names?.balloon ?? property.get("currentghost.balloon.name") ?? ""
            default:
                value = names?.ghost ?? property.get("currentghost.name") ?? routingRegistry.allGhostNames().first ?? "Ourin"
            }
            let line = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            return success(line) + (line.isEmpty ? "" : line + "\r\n")
        case "getnames", "getnamelist":
            return success(routingRegistry.allGhostNames().joined(separator: ","))
        case "getfmo":
            let securityLevel = resolveSecurityLevel(from: requestHeaders)
            guard securityLevel == "local" else {
                return buildResponse(
                    version: version,
                    status: 420,
                    charset: charset,
                    script: nil,
                    data: nil,
                    responseHeaders: responseHeaders
                )
            }
            let payload = buildGetFmoPayload(host: host)
            return success(payload)
        case "getghostnamelist", "getghostuuidlist", "getshellnamelist", "getshelluuidlist",
             "getballoonnamelist", "getballoonuuidlist":
            let prefix = commandKey.hasPrefix("getghost") ? "ghostlist"
                : commandKey.hasPrefix("getshell") ? "currentghost.shelllist" : "balloonlist"
            let uuid = commandKey.hasSuffix("uuidlist")
            var entries = routingRegistry.packageList(prefix: prefix, field: uuid ? "uuid" : "name",
                                                       sessionID: requestHeaders[SstpGhostTarget.sessionHeader])
            if !uuid && prefix == "ghostlist" && entries.isEmpty { entries = routingRegistry.allGhostNames() }
            // Preserve Ourin's one-line fields and provide UKADOC's CRLF list
            // after the header terminator. Keep empty positions in UUID lists.
            let lines = entries.map { $0.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") }
            return success(lines.joined(separator: ",")) + (lines.isEmpty ? "" : lines.joined(separator: "\r\n") + "\r\n")
        case "getheadlinenamelist":
            return success(listPropertyValues(prefix: "headlinelist.index", key: "name", countKey: "headlinelist.count"))
        case "getpluginnamelist":
            return success(listPropertyValues(prefix: "pluginlist.index", key: "name", countKey: "pluginlist.count"))
        case "getversion":
            let versionString = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
                ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                ?? "unknown"
            return success(versionString)
        case "getshortversion":
            let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
            return success(shortVersion)
        case "quiet":
            SstpSessionStore.shared.setQuietMode(true)
            ShioriStatusStore.shared.update(status: "quiet")
            return success("1")
        case "restore":
            SstpSessionStore.shared.setQuietMode(false)
            ShioriStatusStore.shared.update(status: "talking")
            return success("0")
        case "setproperty":
            guard commandArgs.count >= 2 else { return badRequest() }
            let key = commandArgs[0]
            let value = commandArgs[1]
            return property.set(key, value: value) ? success(value) : badRequest()
        case "getproperty":
            guard let key = commandArgs.first else { return badRequest() }
            return success(property.get(key) ?? "")
        case "setcookie":
            guard commandArgs.count >= 2 else { return badRequest() }
            SstpSessionStore.shared.setCookie(sender: sender, name: commandArgs[0], value: commandArgs[1])
            return success(nil)
        case "getcookie":
            guard let name = commandArgs.first, !name.isEmpty else { return badRequest() }
            let value = SstpSessionStore.shared.getCookie(sender: sender, name: name) ?? ""
            return success(value)
        case "dumpsurface":
            host.apply(SstpUIEffect(.dumpSurface(params: commandArgs), requestHeaders: requestHeaders))
            return success(nil)
        case "moveasync":
            func axis(_ token: String) -> Bool {
                token.lowercased() == "fix" || WindowMoveLimits.parse(token, in: WindowMoveLimits.coordinates) != nil
            }
            if commandArgs.first?.hasPrefix("--") == true || commandArgs.first?.lowercased() == "cancel"
                || (2...4).contains(commandArgs.count) {
                guard commandArgs.allSatisfy({ !$0.contains(where: { $0.isNewline }) }) else { return badRequest() }
                if commandArgs.first?.hasPrefix("--") == true {
                    for arg in commandArgs {
                        let pair = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                        guard pair.count == 2 else { return badRequest() }
                        switch pair[0].lowercased() {
                        case "--scope", "--scopeid":
                            guard WindowMoveLimits.parse(String(pair[1]), in: WindowMoveLimits.scopes) != nil else { return badRequest() }
                        case "--time":
                            guard WindowMoveLimits.parse(String(pair[1]), in: WindowMoveLimits.milliseconds) != nil else { return badRequest() }
                        case "--x", "--y":
                            guard axis(String(pair[1])) else { return badRequest() }
                        case "--base", "--base-offset", "--move-offset", "--option", "--event", "--async", "--ease", "--method":
                            break
                        default: return badRequest()
                        }
                    }
                } else if commandArgs.first?.lowercased() == "cancel" {
                    guard commandArgs.count == 1 || (commandArgs.count == 2 && WindowMoveLimits.parse(commandArgs[1], in: WindowMoveLimits.scopes) != nil) else { return badRequest() }
                } else {
                    guard commandArgs.prefix(2).allSatisfy(axis),
                          commandArgs.count < 3 || WindowMoveLimits.parse(commandArgs[2], in: WindowMoveLimits.milliseconds) != nil else { return badRequest() }
                }
                host.apply(SstpUIEffect(.moveAsyncCommand(args: commandArgs), requestHeaders: requestHeaders))
                return success(nil)
            }
            guard commandArgs.count >= 5,
                  let scope = WindowMoveLimits.parse(commandArgs[0], in: WindowMoveLimits.scopes),
                  let x = WindowMoveLimits.parse(commandArgs[1], in: WindowMoveLimits.coordinates),
                  let y = WindowMoveLimits.parse(commandArgs[2], in: WindowMoveLimits.coordinates),
                  let time = WindowMoveLimits.parse(commandArgs[3], in: WindowMoveLimits.milliseconds) else {
                return badRequest()
            }
            let method = commandArgs[4]
            let ignoreSticky = commandArgs.count > 5 ? commandArgs[5].lowercased() == "true" || commandArgs[5] == "1" : false
            host.apply(SstpUIEffect(.moveWindowAsync(scope: scope, x: x, y: y, time: time, method: method, ignoreSticky: ignoreSticky), requestHeaders: requestHeaders))
            return success(nil)
        case "settrayicon", "settasktrayicon":
            guard let filename = commandArgs.first, !filename.isEmpty else { return badRequest() }
            let text = commandArgs.count > 1 ? commandArgs[1] : ""
            host.apply(SstpUIEffect(.setTaskTrayIcon(filename: filename, text: text), requestHeaders: requestHeaders))
            return success(nil)
        case "settrayballoon":
            host.apply(SstpUIEffect(.setTrayBalloon(options: commandArgs), requestHeaders: requestHeaders))
            return success(nil)
        case "callghost":
            guard let target = commandArgs.first, !target.isEmpty else { return badRequest() }
            let options = Array(commandArgs.dropFirst())
            host.apply(SstpUIEffect(.callGhost(name: target, options: options), requestHeaders: requestHeaders))
            return success(nil)
        case "urlexec":
            guard let url = commandArgs.first, !url.isEmpty else { return badRequest() }
            host.apply(SstpUIEffect(.openURL(url), requestHeaders: requestHeaders))
            return success(nil)
        case "ssfexec":
            guard let path = commandArgs.first, !path.isEmpty else { return badRequest() }
            host.apply(SstpUIEffect(.ssfExec(path: path, options: Array(commandArgs.dropFirst())), requestHeaders: requestHeaders))
            return success(nil)
        case "tasklistexec":
            host.apply(SstpUIEffect(.taskListExec(options: commandArgs), requestHeaders: requestHeaders))
            return success(nil)
        case "getcollision":
            let securityLevel = resolveSecurityLevel(from: requestHeaders)
            guard securityLevel == "local" else {
                return buildResponse(
                    version: version,
                    status: 420,
                    charset: charset,
                    script: nil,
                    data: nil,
                    responseHeaders: responseHeaders
                )
            }
            return success(host.collectCollisionList(params: commandArgs, requestHeaders: requestHeaders))
        case "compressarchive":
            let securityLevel = resolveSecurityLevel(from: requestHeaders)
            guard securityLevel == "local" else {
                return buildResponse(
                    version: version,
                    status: 420,
                    charset: charset,
                    script: nil,
                    data: nil,
                    responseHeaders: responseHeaders
                )
            }
            guard commandArgs.count >= 2 else { return badRequest() }
            host.apply(SstpUIEffect(.compressArchive(params: commandArgs), requestHeaders: requestHeaders))
            return success(nil)
        case "extractarchive":
            let securityLevel = resolveSecurityLevel(from: requestHeaders)
            guard securityLevel == "local" else {
                return buildResponse(
                    version: version,
                    status: 420,
                    charset: charset,
                    script: nil,
                    data: nil,
                    responseHeaders: responseHeaders
                )
            }
            guard commandArgs.count >= 2 else { return badRequest() }
            host.apply(SstpUIEffect(.extractArchive(params: commandArgs), requestHeaders: requestHeaders))
            return success(nil)
        default:
            return nil
        }
    }

    /// SSP `ProcNotify`: Sender と User-Agent の両方が無い SEND/NOTIFY は 400。
    private static func refuseIfMissingSenderAndUserAgent(
        request: SSTPRequest,
        version: String,
        charset: String
    ) -> String? {
        let sender = request.headerValue("Sender")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let userAgent = request.headerValue("User-Agent")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard sender.isEmpty && userAgent.isEmpty else { return nil }
        return buildResponse(
            version: version,
            status: 400,
            charset: charset,
            script: nil,
            data: nil,
            responseHeaders: collectPassThruHeaders(from: request.headers)
        )
    }

    /// SSP 拡張 FINE メソッド（ProcNotifyFINE @0x68adf0 互換）。
    ///
    /// リクエスト行は `FINE <subcommand> [SSTP/x.y]`（param_1 は FINE 直後の文字列）。
    /// 行にサブコマンドの無い要求は501。Reference0をサブコマンドと兼用しない。
    ///
    /// - MessageSend: Reference0=宛先ゴースト名（さくら名）, Reference1=けろ名,
    ///   Reference3=内容。宛先を FindActiveGhostFromName 相当で解決し、Reference3 の
    ///   スクリプトを再生する（SSP は PlayScript(ghost, Reference3, 0x82)）。
    /// - SetScript / SetScriptPartial: スクリプト入力ボックス（scriptbox）を表示する
    ///   （SSP は ShowInputBox(id=0x1000001 / 0x3000001, 初期文字列=Reference0)）。
    /// - 一致しないサブコマンド（空を含む）→ 501（SSP は 0x1f5 を返す）。
    private static func handleFine(
        request: SSTPRequest, host: SstpDispatcherHost,
        version: String,
        subcommandFromRequestLine: String?,
        securityContext: ShioriSecurityContext,
        isOwned: Bool
    ) -> String {
        let charset = request.headerValue("Charset") ?? "UTF-8"
        let subcommand = (subcommandFromRequestLine ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !subcommand.isEmpty else {
            // SSP は一致しないサブコマンドで 0x1f5 = 501。空もこれに含まれる。
            return buildResponse(
                version: version,
                status: 501,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        switch subcommand.uppercased() {
        case "MESSAGESEND":
            return handleFineMessageSend(
                request: request,
                version: version,
                securityContext: securityContext,
                isOwned: isOwned
            )
        case "SETSCRIPT", "SETSCRIPTPARTIAL":
            let isPartial = subcommand.uppercased() == "SETSCRIPTPARTIAL"
            let eventID = isPartial ? "OnFineSetScriptPartial" : "OnFineSetScript"
            // 正本どおり ShowInputBox の初期文字列には Reference0 をそのまま渡す。
            let initialText = request.headerValue("Reference0") ?? ""
            if request.route.receiver != nil {
                host.apply(SstpUIEffect(.fineInput(eventID: eventID, initialText: initialText),
                                        requestHeaders: request.routedHeaders))
            } else {
                DispatchQueue.main.async {
                    EventBridge.shared.showFineScriptInput(eventID: eventID, initialText: initialText)
                }
            }
            return buildResponse(
                version: version,
                status: 200,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        default:
            // SSP は一致しないサブコマンドで 0x1f5 = 501。
            return buildResponse(
                version: version,
                status: 501,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
    }

    private static func handleFineMessageSend(
        request: SSTPRequest,
        version: String,
        securityContext: ShioriSecurityContext,
        isOwned: Bool
    ) -> String {
        let charset = request.headerValue("Charset") ?? "UTF-8"
        // 正本: Reference0=宛先（さくら名）, Reference1=けろ名, Reference3=内容。
        let script = request.headerValue("Reference3")
        guard let script, !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // SSP は内容無しで return 0（非200系）＝400 相当。
            return buildResponse(
                version: version,
                status: 400,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        let sakuraName = request.headerValue("Reference0")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let keroName = request.headerValue("Reference1")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var reasons: Set<String> = ["sstp-send", "fine"]
        if securityContext.level == "external" {
            reasons.insert("remote")
        }
        if isOwned {
            reasons.insert("owned")
        }
        if request.options.contains(.notranslate) {
            reasons.insert("notranslate")
        }
        let context = ScriptTranslationContext(
            reasons: reasons,
            eventID: "OnFineMessageSend",
            references: referencesPreservingGaps(from: request),
            isSSTP: true,
            sender: request.headerValue("Sender") ?? "Ourin",
            securityLevel: securityContext.level,
            securityOrigin: securityContext.origin
        )
        // 名前を一意に解決できるときだけ単一対象へ送る。
        // SSPの優先ゴースト選択は未検証のため、宛先未指定を全配信へ置き換えない。
        let didPlay = EventBridge.shared.playFineScript(
            script,
            sakuraName: sakuraName,
            keroName: keroName,
            translationContext: context,
            allows: { request.route.allows(sessionID: $0.sstpUniqueID) })
        if !didPlay {
            // SSP は対象ゴースト不在で 0x1a4 = 420 Refuse。
            return buildResponse(
                version: version,
                status: 420,
                charset: charset,
                script: nil,
                data: nil,
                responseHeaders: collectPassThruHeaders(from: request.headers)
            )
        }
        return buildResponse(
            version: version,
            status: 200,
            charset: charset,
            script: nil,
            data: nil,
            responseHeaders: collectPassThruHeaders(from: request.headers)
        )
    }

    /// `Command` または `Command[arg1,arg2]` 形式を分解する（SSP ProcExecute 互換）。
    private static func parseExecuteCommand(_ command: String) -> (name: String, bracketArgs: [String]) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.firstIndex(of: "[") else {
            return (trimmed, [])
        }
        let name = String(trimmed[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
        var inner = String(trimmed[trimmed.index(after: open)...])
        if inner.hasSuffix("]") {
            inner = String(inner.dropLast())
        }
        let args = inner
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return (name, args)
    }

    private static func buildGetFmoPayload(host: SstpDispatcherHost) -> String {
        let records = host.collectFmoRecords()
        return FmoManager.buildSnapshot(records: records)
    }

    private static func resolveSecurityLevel(from headers: [String: String]) -> String {
        if let origin = headerValue("SecurityOrigin", in: headers),
           !origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return isLocalOrigin(origin) ? "local" : "external"
        }
        let raw = headerValue("SecurityLevel", in: headers)?.lowercased() ?? "local"
        return raw == "external" ? "external" : "local"
    }

    private static func headerValue(_ key: String, in headers: [String: String]) -> String? {
        if let value = headers[key] {
            return value
        }
        return headers.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    private static func listPropertyValues(prefix: String, key: String, countKey: String) -> String {
        guard let countRaw = PropertyManager.shared.get(countKey), let count = Int(countRaw), count > 0 else {
            return ""
        }
        var values: [String] = []
        for index in 0..<count {
            if let value = PropertyManager.shared.get("\(prefix)(\(index)).\(key)"), !value.isEmpty {
                values.append(value)
            }
        }
        return values.joined(separator: ",")
    }

    private static func handleGive(_ request: SSTPRequest, securityContext: ShioriSecurityContext, isOwned: Bool, host: SstpDispatcherHost, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry) -> String {
        routeToShiori(request: request, method: .give, securityContext: securityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
    }

    private static func handleInstall(_ request: SSTPRequest, securityContext: ShioriSecurityContext, isOwned: Bool, host: SstpDispatcherHost, bridge: ShioriBridge, routingRegistry: SstpRoutingRegistry) -> String {
        routeToShiori(request: request, method: .install, securityContext: securityContext, isOwned: isOwned, host: host, bridge: bridge, routingRegistry: routingRegistry)
    }

    private static func resolveEvent(request: SSTPRequest, method: DispatchMethod) -> String {
        if let event = request.headerValue("Event"), !event.isEmpty {
            return event
        }
        switch method {
        case .send:
            return "OnSend"
        case .notify:
            return "OnNotify"
        case .communicate:
            return "OnCommunicate"
        case .execute:
            return "OnExecute"
        case .give:
            return "OnChoiceSelect"
        case .install:
            return "OnInstall"
        }
    }

    private static func referenceMap(from request: SSTPRequest) -> [Int: String] {
        var source: [Int: String] = [:]
        for i in 0..<32 {
            if let ref = request.headerValue("Reference\(i)") {
                source[i] = ref
            }
        }
        if request.method.uppercased() == "COMMUNICATE" {
            // UKADOC OnCommunicate:
            //   Reference0 = 送信元ゴースト名 (Sender ヘッダ)
            //   Reference1 = 発言内容 (Sentence ヘッダ)
            //   Reference2+ = SSTP の ReferenceN（Reference0,1,... を 2 つシフト）
            var shifted: [Int: String] = [
                0: request.headerValue("Sender") ?? "",
                1: request.headerValue("Sentence") ?? ""
            ]
            for (index, value) in source {
                shifted[index + 2] = value
            }
            return shifted
        }
        if request.method.uppercased() == "EXECUTE",
           let command = request.headerValue("Command"),
           !command.isEmpty {
            var shifted: [Int: String] = [0: command]
            for (index, value) in source {
                shifted[index + 1] = value
            }
            return shifted
        }
        return source
    }

    /// 既存runtime配列APIへ渡せる連続prefixだけを返す。
    /// 欠番以降は`buildShioriHeaders`の疎Referenceとして保持する。
    private static func extractReferences(from request: SSTPRequest) -> [String] {
        let map = referenceMap(from: request)
        var refs: [String] = []
        while let value = map[refs.count] {
            refs.append(value)
        }
        return refs
    }

    /// OnTranslate Reference3用。欠番は空要素として位置を保持する。
    private static func referencesPreservingGaps(from request: SSTPRequest) -> [String] {
        let map = referenceMap(from: request)
        guard let highest = map.keys.max() else { return [] }
        return (0...highest).map { map[$0] ?? "" }
    }

    private static func addSparseReferenceHeaders(from request: SSTPRequest, to headers: inout [String: String]) {
        let map = referenceMap(from: request)
        var prefixCount = 0
        while map[prefixCount] != nil { prefixCount += 1 }
        for index in map.keys.sorted() where index >= prefixCount {
            headers["Reference\(index)"] = map[index]
        }
    }

    private static func buildShioriHeaders(
        from request: SSTPRequest,
        charset: String,
        options: Set<SSTPRequest.Option>,
        securityContext: ShioriSecurityContext?
    ) -> [String: String] {
        let sender = request.headerValue("Sender") ?? "Ourin"
        let security = securityContext ?? securityContextFromRequest(request)
        let senderType = request.headerValue("SenderType") ?? "external,sstp"

        var headers: [String: String] = [
            "Charset": charset,
            "Sender": sender,
            "SenderType": senderType,
            "SecurityLevel": security.level
        ]
        // SSP: SecurityOrigin が無い場合はリテラル "null"。
        if let origin = security.origin, !origin.isEmpty {
            headers["SecurityOrigin"] = origin
        } else if let securityOrigin = request.headerValue("SecurityOrigin"),
                  !securityOrigin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headers["SecurityOrigin"] = securityOrigin
        } else {
            headers["SecurityOrigin"] = "null"
        }
        if let status = request.headerValue("Status"), !status.isEmpty {
            headers["Status"] = status
        } else {
            headers["Status"] = ShioriStatusStore.shared.currentStatus
        }
        copyIfPresent("BaseID", from: request, to: &headers)
        // GIVE/1.1 の文書。偽春菜期の栞は、ここから話題の語を拾う。
        if request.method.uppercased() == "GIVE" { copyIfPresent("Document", from: request, to: &headers) }
        copyIfPresent("Marker", from: request, to: &headers)
        copyIfPresent("ErrorLevel", from: request, to: &headers)
        copyIfPresent("ErrorDescription", from: request, to: &headers)
        // COMMUNICATE は送信元が現在の Surface を付加できる。受信側の SHIORI
        // はこのヘッダを OnCommunicate の文脈として参照するため、応答側の
        // Surface 処理だけでなく入力経路にも保持して渡す。
        copyIfPresent("Surface", from: request, to: &headers)
        copyIfPresent("BalloonOffset", from: request, to: &headers)
        copyIfPresent("Age", from: request, to: &headers)
        copyIfPresent("MarkerSend", from: request, to: &headers)
        copyIfPresent("ReceiverGhostName", from: request, to: &headers)
        copyIfPresent("ReceiverGhostHWnd", from: request, to: &headers)
        copyIfPresent("ReceiverGhostUUID", from: request, to: &headers)
        headers[SstpGhostTarget.sessionHeader] = request.route.receiver?.sessionID
        copyIfPresent("X-UKATEC-Spec", from: request, to: &headers)
        if let hWnd = request.headerValue("HWnd"), !hWnd.isEmpty {
            headers["HWnd"] = hWnd
        } else if let hWnd = request.hWnd {
            headers["HWnd"] = String(hWnd)
        }
        headers.merge(collectPassThruHeaders(from: request.headers)) { lhs, _ in lhs }
        addSparseReferenceHeaders(from: request, to: &headers)
        return headers
    }

    private static func securityContextFromRequest(_ request: SSTPRequest) -> ShioriSecurityContext {
        if let origin = request.headerValue("SecurityOrigin"),
           !origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return isLocalOrigin(origin) ? .local : ShioriSecurityContext.external(origin: origin)
        }
        let raw = request.headerValue("SecurityLevel")?.lowercased() ?? "local"
        return raw == "external" ? ShioriSecurityContext.external(origin: nil) : .local
    }

    private struct ShioriMappedResponse {
        let status: Int?
        let script: String?
        let value: String?
        let valueNotify: String?
        let data: String?
        let statusHeader: String?
        let responseHeaders: [String: String]
    }

    private static func mapShioriResponse(_ response: String) -> ShioriMappedResponse {
        if !response.uppercased().hasPrefix("SHIORI/") {
            return ShioriMappedResponse(
                status: nil,
                script: response,
                value: nil,
                valueNotify: nil,
                data: nil,
                statusHeader: nil,
                responseHeaders: [:]
            )
        }
        let lines = response.components(separatedBy: "\r\n")
        let statusCode: Int? = {
            guard let first = lines.first else { return nil }
            let parts = first.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { return nil }
            return Int(parts[1])
        }()
        var script: String?
        var value: String?
        var valueNotify: String?
        var data: String?
        var statusHeader: String?
        var responseHeaders: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let originalKey = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
            let key = originalKey.lowercased()
            let val = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "script":
                script = val
            case "value":
                value = val
            case "valuenotify":
                valueNotify = val
            case "data":
                data = val
            case "status":
                statusHeader = val
                responseHeaders["Status"] = val
            case "surface":
                responseHeaders["Surface"] = val
            case "balloon":
                responseHeaders["Balloon"] = val
            case "icon":
                responseHeaders["Icon"] = val
            case "scriptoption":
                responseHeaders["ScriptOption"] = val
            case "baseid":
                responseHeaders["BaseID"] = val
            case "marker":
                responseHeaders["Marker"] = val
            case "errorlevel":
                responseHeaders["ErrorLevel"] = val
            case "errordescription":
                responseHeaders["ErrorDescription"] = val
            case "balloonoffset":
                responseHeaders["BalloonOffset"] = val
            case "age":
                responseHeaders["Age"] = val
            case "markersend":
                responseHeaders["MarkerSend"] = val
            default:
                if key.hasPrefix("reference"),
                   let index = Int(key.dropFirst("reference".count)), index >= 0 {
                    responseHeaders["Reference\(index)"] = val
                } else if key == "x-sstp-passthru" || key.hasPrefix(passThruPrefix)
                            || key.hasPrefix("x-sstp-return-") {
                    responseHeaders[originalKey] = val
                }
                continue
            }
        }
        if let valueNotify, !valueNotify.isEmpty {
            responseHeaders["ValueNotify"] = valueNotify
        }
        return ShioriMappedResponse(
            status: statusCode,
            script: script,
            value: value,
            valueNotify: valueNotify,
            data: data,
            statusHeader: statusHeader,
            responseHeaders: responseHeaders
        )
    }

    private static func buildResponse(
        version: String,
        status: Int,
        charset: String,
        script: String?,
        data: String?,
        responseHeaders: [String: String]
    ) -> String {
        var response = SSTPResponse(
            version: version,
            statusCode: status,
            headers: ["Charset": charset]
        )
        response.setScript(script)
        response.setData(data)
        response.setHeaders(responseHeaders)
        return response.toWireFormat()
    }

    private static func collectPassThruHeaders(from headers: [String: String]) -> [String: String] {
        var passThru: [String: String] = [:]
        var returnHeaders: [String: String] = [:]
        for (key, value) in headers {
            let lower = key.lowercased()
            if lower == "x-sstp-passthru" || lower.hasPrefix(passThruPrefix) {
                passThru[key] = value
            } else if lower.hasPrefix("x-sstp-return-") {
                // SSP ParseGenericHeaders: PassThru が無ければ Return にフォールバック。
                returnHeaders[key] = value
            }
        }
        return passThru.isEmpty ? returnHeaders : passThru
    }

    /// SSP `SPSSTPServer_ConvertShioriResultToSSTPResult`: 標準外ステータスは 204。
    private static func convertShioriStatusToSSTP(_ status: Int) -> Int {
        switch status {
        case 200, 400, 408, 409, 501, 503:
            return status
        case 204:
            return 204
        default:
            return 204
        }
    }

    private static func isForceActivateHeader(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let lower = raw.lowercased()
        if lower == "true" || lower == "enable" { return true }
        if let number = Int(raw), number != 0 { return true }
        return false
    }

    private static func copyIfPresent(_ key: String, from request: SSTPRequest, to target: inout [String: String]) {
        if let value = request.headerValue(key), !value.isEmpty {
            target[key] = value
        }
    }

    /// UKADOC「IfGhostによるスクリプト振り分け」でデフォルトゴースト（さくら）扱いとなる名前。
    /// これらの Script はデフォルトスクリプトとしても機能する。
    private static let defaultGhostAliases: Set<String> = ["さくら", "エミリ", "えみりぃ"]

    /// 再生・応答に使うスクリプトを決定する。
    /// IfGhost と Script は出現順で対応付けられ、最初の IfGhost より前の Script はデフォルトスクリプト。
    /// IfGhost 一致 > SHIORI 応答スクリプト > デフォルトスクリプト（Script ヘッダ）の順で採用する。
    private static func resolveScript(
        forGhost ghostName: String?,
        keroName: String? = nil,
        sessionID: String? = nil,
        request: SSTPRequest,
        shioriScript: String?
    ) -> String? {
        let bindings = request.scriptBindings
        let shiori = (shioriScript?.isEmpty == false) ? shioriScript : nil
        let defaultScript = bindings.first { binding in
            guard let ifGhost = binding.ifGhost else { return true }
            return defaultGhostAliases.contains(sakuraName(of: ifGhost).lowercased())
        }?.script
        guard bindings.contains(where: { $0.ifGhost != nil }) else {
            // IfGhost 無し: SHIORI 応答を優先し、無ければ Script ヘッダを保険として使う
            return shiori ?? defaultScript
        }
        let activeSession = sessionID ?? request.route.receiver?.sessionID ?? request.route.primary?.sessionID
        let target = ghostName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let matched = bindings.first(where: { binding in
               guard let ifGhost = binding.ifGhost else { return false }
               if UkagakaPackageIdentity.isUUID(ifGhost) {
                   return request.route.matches(uuid: ifGhost, sessionID: activeSession)
               }
               guard let target, !target.isEmpty else { return false }
               return ifGhostMatches(ifGhost, sakuraName: target, keroName: keroName)
           }),
           !matched.script.isEmpty {
            return matched.script
        }
        return shiori ?? defaultScript
    }

    /// IfGhost の名前が対象ゴーストのキャラクター名と一致するか判定する。
    /// UKADOC: `\0側名,\1側名` のペア指定では両方の名前が一致する必要がある。
    private static func ifGhostMatches(_ ifGhost: String, sakuraName: String, keroName: String?) -> Bool {
        let names = ifGhost.split(separator: ",", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let expectedSakura = names.first,
              expectedSakura.caseInsensitiveCompare(sakuraName) == .orderedSame else {
            return false
        }
        guard names.count > 1 else { return true }
        guard let expectedKero = names.dropFirst().first,
              !expectedKero.isEmpty,
              let keroName,
              expectedKero.caseInsensitiveCompare(keroName) == .orderedSame else {
            return false
        }
        return true
    }

    /// IfGhost ヘッダから \0 側名を取り出す（デフォルトゴースト判定用）。
    private static func sakuraName(of ifGhost: String) -> String {
        ifGhost.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ifGhost
    }

    private static func currentGhostIdentity(routingRegistry: SstpRoutingRegistry) -> (sakura: String?, kero: String?) {
        let sakura = PropertyManager.shared.get("currentghost.scope(0).name")
            ?? PropertyManager.shared.get("currentghost.sakuraname")
            ?? PropertyManager.shared.get("currentghost.name")
            ?? routingRegistry.allGhostNames().first
        let kero = PropertyManager.shared.get("currentghost.scope(1).name")
            ?? PropertyManager.shared.get("currentghost.keroname")
        return (sakura, kero)
    }

    /// 確定したスクリプトをバルーンで再生する。IfGhost がある場合はゴースト毎に振り分ける。
    /// - Parameter notify: true の場合は通知系再生（runNotifyScript）を行う。
    @discardableResult
    private static func playScriptOnGhosts(
        request: SSTPRequest,
        shioriScript: String?,
        notify: Bool = false,
        scriptOptions: Set<String> = [],
        securityContext: ShioriSecurityContext,
        isOwned: Bool
    ) -> String? {
        var reasons: Set<String> = []
        switch request.method.uppercased() {
        case "SEND": reasons.insert("sstp-send")
        case "COMMUNICATE": reasons.insert("communicate")
        default: break
        }
        if securityContext.level == "external" {
            reasons.insert("remote")
        }
        if isOwned {
            reasons.insert("owned")
        }
        if request.options.contains(.notranslate) || scriptOptions.contains("notranslate") {
            reasons.insert("notranslate")
        }
        let context = ScriptTranslationContext(
            reasons: reasons,
            eventID: request.headerValue("Event"),
            references: referencesPreservingGaps(from: request),
            isSSTP: true,
            sender: request.headerValue("Sender") ?? "Ourin",
            securityLevel: securityContext.level,
            securityOrigin: securityContext.origin
        )
        return EventBridge.shared.playTranslatedScriptOnGhostsResolving(
            ghostName: request.route.receiver == nil ? request.receiverGhostName : nil,
            notify: notify,
            translationContext: context
        ) { manager in
            guard request.route.allows(sessionID: manager.sstpUniqueID) else { return nil }
            let sakuraName = manager.ghostConfig?.sakuraName ?? manager.ghostConfig?.name
            return resolveScript(
                forGhost: sakuraName ?? request.receiverGhostName,
                keroName: manager.ghostConfig?.keroName,
                sessionID: manager.sstpUniqueID,
                request: request,
                shioriScript: shioriScript
            )
        }
    }

    private static func isLocalOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), let host = url.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private static func isSupportedVersion(_ version: String) -> Bool {
        let normalized = version.uppercased()
        guard normalized.hasPrefix("SSTP/") else { return false }
        return normalized.hasPrefix("SSTP/1.")
    }

    private static func normalizeGhostNameForCompatibility(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.removingPercentEncoding ?? trimmed
    }

    private static func requestSize(_ request: SSTPRequest) -> Int {
        var total = request.method.utf8.count + request.version.utf8.count + request.body.count
        for (key, value) in request.headers {
            total += key.utf8.count + value.utf8.count + 4
        }
        return total
    }
}
