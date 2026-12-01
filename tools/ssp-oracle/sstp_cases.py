"""SSTP 比較のケース定義。

各ケースは request（生の SSTP 要求）と、必要なら shioriResponses（イベント ID → 栞が返す SHIORI 応答）を持つ。
検証用の栞は、ここに無いイベントには 204 No Content を返す。
"""

NOISE_PREFIXES = ("OnMouse", "OnOverlap", "OnOtherOverlap", "OnBalloonTimeout", "OnBalloonClose", "OnKeyPress")

NOISE_EVENTS = {
    "OnSecondChange", "OnMinuteChange", "OnKeyPress", "OnBatteryNotify", "OnMouseMove", "OnMouseHover",
    "OnMouseEnter", "OnMouseLeave", "OnMouseEnterAll", "OnMouseLeaveAll", "otherghostname", "rateofusegraph",
    "OnNotifyCursorInfo", "OnSurfaceRestore", "OnOtherGhostTalk", "OnTrayBalloonTimeout", "OnSysResume",
    "OnDisplayChange", "OnDisplayChangeEx", "OnDisplayHandover", "OnScreenSaverStart", "OnScreenSaverEnd",
}

CRLF = "\r\n"


def req(start: str, *headers: str) -> str:
    return start + CRLF + "".join(h + CRLF for h in headers) + CRLF


def shiori(status: str, *headers: str) -> str:
    return "SHIORI/3.0 " + status + CRLF + "Charset: UTF-8" + CRLF + "Sender: oracle" + CRLF + "".join(
        h + CRLF for h in headers) + CRLF


S = "Sender: ourin-oracle"
U = "Charset: UTF-8"
VALUE = shiori("200 OK", r"Value: \0\s[0]oracle\e")

CASES: list[dict] = []


def case(id: str, category: str, request: str, note: str = "", **kw) -> None:
    CASES.append({"id": id, "category": category, "request": request, "note": note, **kw})


# --- 要求行・版数・不正な要求 -------------------------------------------------
case("version_send_1_0", "version", req("SEND SSTP/1.0", S, r"Script: \0\e", U))
case("version_send_1_1", "version", req("SEND SSTP/1.1", S, r"Script: \0\e", U))
case("version_send_1_2", "version", req("SEND SSTP/1.2", S, r"Script: \0\e", U))
case("version_send_1_3", "version", req("SEND SSTP/1.3", S, r"Script: \0\e", U))
case("version_send_1_4", "version", req("SEND SSTP/1.4", S, r"Script: \0\e", U))
case("version_send_1_5", "version", req("SEND SSTP/1.5", S, r"Script: \0\e", U))
case("version_notify_1_0", "version", req("NOTIFY SSTP/1.0", S, "Event: OnOracleNotify", U))
case("version_notify_1_1", "version", req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", U))
case("version_execute_1_0", "version", req("EXECUTE SSTP/1.0", S, "Command: GetName", U))
case("version_execute_1_2", "version", req("EXECUTE SSTP/1.2", S, "Command: GetName", U))
case("version_execute_1_3", "version", req("EXECUTE SSTP/1.3", S, "Command: GetName", U))
case("version_communicate_1_1", "version", req("COMMUNICATE SSTP/1.1", S, "Sentence: hello", U))
case("version_communicate_1_2", "version", req("COMMUNICATE SSTP/1.2", S, "Sentence: hello", U))
case("version_give_1_1", "version", req("GIVE SSTP/1.1", S, "Document: hello", U))
case("method_unknown", "malformed", req("FOO SSTP/1.4", S, U))
case("method_lowercase_send", "malformed", req("send SSTP/1.4", S, r"Script: \0\e", U))
case("malformed_no_version", "malformed", req("SEND", S, r"Script: \0\e", U))
case("malformed_lowercase_protocol", "malformed", req("SEND sstp/1.4", S, r"Script: \0\e", U))
case("malformed_header_without_colon", "malformed", req("SEND SSTP/1.4", S, "BrokenHeader", r"Script: \0\e", U))
case("malformed_header_no_space", "malformed", req("SEND SSTP/1.4", "Sender:ourin-oracle", r"Script:\0\e", U))
case("malformed_header_lowercase_names", "malformed", req("SEND SSTP/1.4", "sender: ourin-oracle", r"script: \0\e", "charset: UTF-8"))

# --- Sender / User-Agent ------------------------------------------------------
case("sender_missing_send", "sender", req("SEND SSTP/1.4", r"Script: \0\e", U))
case("sender_missing_notify", "sender", req("NOTIFY SSTP/1.1", "Event: OnOracleNotify", U))
case("sender_useragent_only_send", "sender", req("SEND SSTP/1.4", "User-Agent: oracle-agent/1.0", r"Script: \0\e", U))
case("sender_useragent_only_notify", "sender", req("NOTIFY SSTP/1.1", "User-Agent: oracle-agent/1.0", "Event: OnOracleNotify", U))
case("sender_missing_execute", "sender", req("EXECUTE SSTP/1.1", "Command: GetName", U))
case("sender_empty_value", "sender", req("SEND SSTP/1.4", "Sender: ", r"Script: \0\e", U))
case("sender_forwarded_to_shiori", "sender", req("NOTIFY SSTP/1.1", "Sender: Oracle Sender Name", "Event: OnOracleNotify", U))

# --- SEND / NOTIFY と SHIORI のやり取り --------------------------------------
case("send_script_only", "send", req("SEND SSTP/1.4", S, r"Script: \0\s[0]hello\e", U))
case("send_event_value", "send", req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Reference0: r0", U),
     shioriResponses={"OnOracleSend": VALUE})
case("send_event_204_without_script", "send", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U))
case("send_event_204_with_script_fallback", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", r"Script: \0fallback\e", U))
case("send_event_value_with_script", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", r"Script: \0fallback\e", U),
     shioriResponses={"OnOracleSend": VALUE})
case("send_references_0_to_7", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", *[f"Reference{i}: v{i}" for i in range(8)], U))
case("send_references_gap", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Reference0: a", "Reference2: c", "Reference5: f", U))
case("send_references_high_index", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Reference0: a", "Reference20: u", U))
case("send_references_out_of_order", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Reference1: b", "Reference0: a", U))
case("send_reference_with_byte1", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Reference0: a\x01b", U))
case("send_japanese_reference", "send",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Reference0: 日本語テキスト", U))
case("notify_event_basic", "notify",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "Reference0: a", "Reference1: b", U))
case("notify_event_value_ignored", "notify", req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", U),
     shioriResponses={"OnOracleNotify": VALUE})
case("notify_event_valuenotify", "notify", req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", U),
     shioriResponses={"OnOracleNotify": shiori("200 OK", r"ValueNotify: \![set,trayicon,,]")})
case("notify_without_event", "notify", req("NOTIFY SSTP/1.1", S, U))
case("notify_with_script", "notify",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", r"Script: \0notified\e", U))
case("send_option_notify", "notify",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Option: notify", U),
     shioriResponses={"OnOracleSend": VALUE})
case("send_without_event_or_script", "send", req("SEND SSTP/1.4", S, U))

# --- SHIORI の応答ステータスと応答ヘッダ ------------------------------------
for code in ["204 No Content", "311 Not Enough", "312 Advice", "400 Bad Request", "418 I'm a teapot",
             "500 Internal Server Error", "999 Unknown"]:
    num = code.split()[0]
    case(f"shiori_status_{num}_send", "shiori-status", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
         shioriResponses={"OnOracleSend": shiori(code)})
    case(f"shiori_status_{num}_notify", "shiori-status", req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", U),
         shioriResponses={"OnOracleNotify": shiori(code)})
case("shiori_status_200_without_value", "shiori-status", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK")})
case("shiori_status_200_empty_value", "shiori-status", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", "Value: ")})
case("shiori_response_references", "shiori-headers", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", r"Value: \0\e", "Reference0: back0", "Reference1: back1")})
case("shiori_response_passthru", "shiori-headers", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", r"Value: \0\e", "X-SSTP-PassThru-Answer: 42")})
case("shiori_response_custom_header", "shiori-headers", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", r"Value: \0\e", "X-Custom: kept?")})
case("shiori_response_marker_errorlevel", "shiori-headers", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", r"Value: \0\e", "Marker: mk", "ErrorLevel: warning",
                                            "ErrorDescription: desc", "BalloonOffset: 1,2", "Age: 3")})
case("shiori_response_data_header", "shiori-headers", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", r"Value: \0\e", "Data: payload")})
case("shiori_response_x_sstp_return", "shiori-headers",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "X-SSTP-PassThru-Echo: from-request", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", r"Value: \0\e", "X-SSTP-Return-Echo: returned")})
case("shiori_response_script_header", "shiori-headers", req("SEND SSTP/1.4", S, "Event: OnOracleSend", U),
     shioriResponses={"OnOracleSend": shiori("200 OK", r"Script: \0via-script\e")})
case("request_passthru_forwarded", "passthru",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "X-SSTP-PassThru-Foo: bar", U))
case("request_passthru_lowercase", "passthru",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "x-sstp-passthru-foo: bar", U))
case("request_custom_header_not_forwarded", "passthru",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "X-Custom-Request: v", U))

# --- セキュリティ関連ヘッダ ---------------------------------------------------
case("security_default", "security", req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", U))
case("security_level_local", "security",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "SecurityLevel: local", U))

# --- 文字コード ---------------------------------------------------------------
case("charset_shift_jis", "charset",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "Reference0: 日本語", "Charset: Shift_JIS"),
     encoding="cp932")
case("charset_missing", "charset", req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "Reference0: abc"))
case("charset_euc_jp", "charset",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "Reference0: 日本語", "Charset: EUC-JP"),
     encoding="euc_jp")
case("charset_unknown", "charset",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "Reference0: abc", "Charset: X-Unknown-Charset"))
case("charset_utf8_lowercase", "charset",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "Reference0: あ", "Charset: utf-8"))

# --- Option -------------------------------------------------------------------
case("option_nodescript", "option",
     req("SEND SSTP/1.4", S, "Event: OnOracleSend", "Option: nodescript", U), shioriResponses={"OnOracleSend": VALUE})
case("option_notranslate", "option",
     req("SEND SSTP/1.4", S, r"Script: \0x\e", "Option: notranslate", U))
case("option_translate_default", "option", req("SEND SSTP/1.4", S, r"Script: \0x\e", U))
case("option_nobreak", "option", req("SEND SSTP/1.4", S, r"Script: \0x\e", "Option: nobreak", U))
case("option_multiple", "option", req("SEND SSTP/1.4", S, r"Script: \0x\e", "Option: nodescript,notranslate", U))

# --- IfGhost / ReceiverGhostName ----------------------------------------------
case("ifghost_match", "ifghost",
     req("SEND SSTP/1.1", S, "IfGhost: Oracle,OracleKero", r"Script: \0matched\e", "IfGhost: Other", r"Script: \0other\e", U))
case("ifghost_sakura_only", "ifghost",
     req("SEND SSTP/1.1", S, "IfGhost: Oracle", r"Script: \0sakura-only\e", U))
case("ifghost_no_match_with_default", "ifghost",
     req("SEND SSTP/1.1", S, r"Script: \0default\e", "IfGhost: Nobody", r"Script: \0nobody\e", U))
case("ifghost_no_match_only", "ifghost",
     req("SEND SSTP/1.1", S, "IfGhost: Nobody", r"Script: \0nobody\e", U))
case("receiver_ghostname_match", "receiver",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "ReceiverGhostName: OracleGhost", U))
case("receiver_ghostname_sakura_match", "receiver",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "ReceiverGhostName: Oracle", U))
case("receiver_ghostname_no_match", "receiver",
     req("NOTIFY SSTP/1.1", S, "Event: OnOracleNotify", "ReceiverGhostName: Nobody", U))

# --- EXECUTE ------------------------------------------------------------------
for command in ["GetName", "GetNames", "GetVersion", "GetShortVersion", "GetGhostNameList", "GetShellNameList",
                "GetBalloonNameList", "GetHeadlineNameList", "GetPluginNameList", "GetShellName",
                "GetBalloonName", "GetFMO", "Quiet", "Restore", "NoSuchCommand"]:
    case(f"execute_{command}", "execute", req("EXECUTE SSTP/1.1", S, f"Command: {command}", U))
# 大文字・小文字だけが違う ID はファイル名が衝突するので、別の名前にする。
case("execute_lowercase_getname", "execute", req("EXECUTE SSTP/1.1", S, "Command: getname", U))
case("execute_uppercase_getversion", "execute", req("EXECUTE SSTP/1.1", S, "Command: GETVERSION", U))
case("execute_missing_command", "execute", req("EXECUTE SSTP/1.1", S, U))
case("execute_getproperty_bracket", "execute",
     req("EXECUTE SSTP/1.1", S, "Command: GetProperty[currentghost.name]", U))
case("execute_getproperty_reference", "execute",
     req("EXECUTE SSTP/1.1", S, "Command: GetProperty", "Reference0: currentghost.name", U))
case("execute_getproperty_unknown", "execute",
     req("EXECUTE SSTP/1.1", S, "Command: GetProperty[no.such.property]", U))
case("execute_setcookie", "execute",
     req("EXECUTE SSTP/1.1", S, "Command: SetCookie", "Reference0: oraclekey", "Reference1: oraclevalue", U))
case("execute_getcookie", "execute",
     req("EXECUTE SSTP/1.1", S, "Command: GetCookie", "Reference0: oraclekey", U))
case("execute_getcookie_missing", "execute",
     req("EXECUTE SSTP/1.1", S, "Command: GetCookie", "Reference0: nokey", U))
case("execute_getname_1_0", "execute", req("EXECUTE SSTP/1.0", S, "Command: GetName", U))

# --- COMMUNICATE / GIVE -------------------------------------------------------
case("communicate_sentence", "communicate",
     req("COMMUNICATE SSTP/1.1", S, "Sentence: hello oracle", U))
case("communicate_with_references", "communicate",
     req("COMMUNICATE SSTP/1.2", S, "Sentence: hello", "Reference0: r0", "Reference1: r1", U))
case("communicate_value", "communicate",
     req("COMMUNICATE SSTP/1.1", S, "Sentence: hello", U),
     shioriResponses={"OnCommunicate": shiori("200 OK", r"Value: \0reply\e")})
case("communicate_age_surface", "communicate",
     req("COMMUNICATE SSTP/1.2", S, "Sentence: hello", "Age: 2", "Surface: 0,10", U))
case("give_document", "give", req("GIVE SSTP/1.1", S, "Document: some text", U))
case("give_songname", "give", req("GIVE SSTP/1.1", S, "SongName: some song", U))

# --- Entry --------------------------------------------------------------------
case("entry_single", "entry", req("SEND SSTP/1.4", S, r"Script: \0\e", "Entry: oracle,entryvalue", U))

# --- スクリプトから栞へ届く値（環境変数・\![raise] 等） ------------------------
def script_case(id: str, script: str, note: str = "", extra: dict | None = None, settle: float = 2.5, **kw) -> None:
    """栞の応答（Value）に入れたスクリプトを SSP に実行させ、その結果として栞へ届く要求を記録する。

    SSP は SSTP で直接送られたスクリプトの \\![raise] 等を実行しないため、OnOracleScript の応答に載せる。
    """
    responses = {"OnOracleScript": shiori("200 OK", "Value: " + script)}
    responses.update(extra or {})
    case(id, "script-to-shiori", req("SEND SSTP/1.4", S, "Event: OnOracleScript", U), note=note, settle=settle,
         shioriResponses=responses, **kw)


case("sstp_direct_script_raise_ignored", "send", req("SEND SSTP/1.4", S, r"Script: \![raise,OnOracleRaise,a,b]\e", U),
     note="SSP は SSTP で直接送られたスクリプトの \\![raise] を実行しない", settle=2.5)
script_case("raise_basic", r"\![raise,OnOracleRaise,a,b,c]\e")
script_case("raise_many_references", r"\![raise,OnOracleRaise," + ",".join(f"r{i}" for i in range(12)) + r"]\e")
script_case("raise_quoted_comma", r'\![raise,OnOracleRaise,"a,b",c]\e')
script_case("raise_escaped_bracket", r"\![raise,OnOracleRaise,a\]b,c]\e")
script_case("raise_doubled_quote", r'\![raise,OnOracleRaise,"say ""hi""",x]\e')
script_case("notify_tag", r"\![notify,OnOracleNotifyTag,a,b]\e")
script_case("embed_tag", r"\![embed,OnOracleEmbed,a]\e",
            extra={"OnOracleEmbed": shiori("200 OK", r"Value: embedded")})
script_case("raise_env_escaped_percent", r"\![raise,OnOracleEnv,\%selfname,100\%]\e")
script_case("raise_env_unknown", r"\![raise,OnOracleEnv,%nosuchvariable,%]\e")
script_case("get_property_tag", r"\![get,property,OnOracleProp,currentghost.name,currentghost.sakuraname,currentghost.kero.name]\e")
script_case("get_property_unknown_key", r"\![get,property,OnOracleProp,no.such.key]\e")
script_case("timerraise_zero", r"\![timerraise,0,0,OnOracleTimer,a]\e", note="0 は解除の意味")
script_case("raiseother_self", r"\![raiseother,OracleGhost,OnOracleRaiseOther,a]\e")
script_case("raise_unicode", r"\![raise,OnOracleRaise,日本語,😀]\e")
script_case("raise_backslash_reference", r"\![raise,OnOracleRaise,C:\\path\\file,a\b]\e")

# --- プロパティ（\![get,property] で値の有無を確かめる） -------------------------
PROPERTY_GROUPS = {
    "property_system": [
        "system.year", "system.month", "system.day", "system.hour", "system.minute", "system.second",
        "system.millisecond", "system.dayofweek", "system.cursor.pos", "system.os.type", "system.os.name",
        "system.os.version", "system.os.build", "system.cpu.num", "system.cpu.vendor", "system.cpu.name",
        "system.memory.load", "system.memory.phyt", "system.memory.phya",
    ],
    "property_baseware": [
        "baseware.version", "baseware.name", "ghostlist.count", "activeghostlist.count", "balloonlist.count",
        "headlinelist.count", "pluginlist.count", "history.ghost.count", "history.balloon.count",
    ],
    "property_currentghost": [
        "currentghost.name", "currentghost.sakuraname", "currentghost.keroname", "currentghost.craftmanw",
        "currentghost.craftman", "currentghost.path", "currentghost.icon", "currentghost.homeurl",
        "currentghost.username", "currentghost.status", "currentghost.scope.count",
        "currentghost.shelllist.count", "currentghost.shelllist.current.name", "currentghost.shelllist.current.path",
        "currentghost.balloon.name", "currentghost.balloon.path", "currentghost.seriko.defaultsurface",
    ],
    "property_scope": [
        "currentghost.scope(0).surface.num", "currentghost.scope(0).x", "currentghost.scope(0).y",
        "currentghost.scope(0).rect", "currentghost.scope(0).name", "currentghost.scope(1).name",
        "currentghost.scope(1).surface.num", "currentghost.scope(0).seriko.defaultsurface",
        "currentghost.mousecursor.text", "currentghost.balloon.scope(0).validwidth",
    ],
    "property_lists": [
        "ghostlist(OracleGhost).name", "ghostlist(OracleGhost).sakuraname", "ghostlist(OracleGhost).path",
        "ghostlist.index(0).name", "activeghostlist.index(0).name", "balloonlist.index(0).name",
        "currentghost.shelllist.index(0).name", "currentghost.shelllist(master).path",
    ],
}
for _id, _keys in PROPERTY_GROUPS.items():
    script_case(_id, r"\![get,property,OnOracleProp," + ",".join(_keys) + r"]\e",
                note="値は環境で変わるため、空かどうかだけを比べる", settle=6.0)

# --- 本文中の環境変数（SSP は OnTranslate より前に展開する。OnTranslate の Reference0 で確かめる） ---
script_case("env_text_escaped", r"\0x[\%selfname][100\%][\\%selfname]\e")
script_case("env_text_time_shapes", r"\0x[%year][%month][%day][%hour][%minute][%second]\e",
            note="値は時刻で変わる。数字を 9 に置き換えて形だけを比べる")
script_case("env_text_property", r"\0x[%property[currentghost.name]][%property[no.such.key]][%property[baseware.name]]\e")
script_case("env_text_screen", r"\0x[%screenwidth][%screenheight]\e", note="数字を 9 に置き換えて形だけを比べる")
script_case("env_text_adjacent", r"\0%selfname%keroname%selfnameさん\e")
script_case("env_text_inside_quote_tag", r"\0\_q%selfname\_q\e")
