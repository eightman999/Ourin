# SUPPORTED SAKURA SCRIPT (Ourin)

This document lists the SakuraScript commands currently implemented in Ourin, based on `SakuraScriptEngine.swift` parsing and `GhostManager.swift` execution paths.

> This file is a summary. For the comprehensive per-command list (including all `\![set,...]`/`\![enter,...]`/`\![lock,...]` subcommands), see `SAKURASCRIPT_COMMANDS_SUPPORTED_ja-jp.md` / `SAKURASCRIPT_COMMANDS_SUPPORTED_en-us.md`.

Status marks:
- ✅ Implemented
- ⚠️ Partially implemented / limited options
- ❌ Not implemented

## Scope commands

- ✅ `\0` / `\1` / `\h` / `\u`
- ✅ `\pN` (one digit), `\p[n]`

## Surface commands

- ✅ `\sN` (one digit), `\s[n]`
- ✅ `\i[n]`, `\i[n,wait]`
- ✅ `\![anim,clear,ID]`
- ✅ `\![anim,pause,ID]`
- ✅ `\![anim,resume,ID]`
- ✅ `\![anim,offset,ID,x,y]`
- ⚠️ `\![anim,add,...]` (`overlay`, `base`, `bind`, `text` implemented; other variants are limited)
- ✅ `\![anim,stop]`
- ✅ `\![bind,category,part,value]`

## Balloon / text commands

- ✅ `\n`, `\n[half]`, `\n[percent]`
- ✅ `\bN` (one digit), `\b[n]`, `\b[...]`
- ✅ `\C`
- ✅ `\c[...]`
- ⚠️ `\f[...]` (major style controls implemented; unsupported subcommands are ignored)
- ✅ `\_l[x,y]`
- ✅ `\_v` / `\_V`

## Character change commands

- ✅ `\4` / `\5`
- ✅ `\![change,ghost,...]`
- ✅ `\![change,shell,...]`
- ✅ `\![change,balloon,...]`

## Wait commands

- ✅ `\wN` (`1`–`9`), `\w[n]` (Ourin extension). `\w10` waits 50 ms, then displays `0`. Write `\_w[500]` for a 500 ms wait in a portable script. [UKADOC](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#w)
- ✅ `\_w[ms]`
- ✅ `\__w[...]` (`clear`, numeric timing, and `animation,ID` wait implemented)
- ✅ `\t`
- ✅ `\x`, `\x[noclear]`

## Choice commands

- ✅ `\q[...]`
- ✅ `\*`
- ✅ `\a`
- ✅ `\z`
- ✅ `\-`
- ✅ `\__q[...]`

## Event commands

- ✅ `\e` ends the current execution path. Following text and commands are ignored once that path reaches the tag.
- ✅ `\![raise,...]`
- ✅ `\![notify,...]`
- ✅ `\![raiseother,...]` / `\![notifyother,...]`
- ✅ `\![raiseplugin,...]` / `\![notifyplugin,...]`
- ✅ `\![timerraise,...]` / `\![timernotify,...]`
- ✅ `\![timerraiseother,...]` / `\![timernotifyother,...]`
- ✅ `\![timerraiseplugin,...]` / `\![timernotifyplugin,...]`
- ✅ `\![embed,...]`

## Sound commands

- ✅ `\8[filename]`
- ✅ `\![sound,play,...]`
- ✅ `\![sound,load,...]`
- ✅ `\![sound,loop,...]`
- ✅ `\![sound,wait,...]`
- ✅ `\![sound,pause,...]`
- ✅ `\![sound,resume,...]`
- ✅ `\![sound,stop,...]`
- ✅ `\![sound,option,...]`

## Open commands

- ✅ `\v`
- ✅ `\6`
- ✅ `\7`
- ✅ `\+`
- ✅ `\_+`
- ⚠️ `\![open,...]` (many subcommands implemented; behavior varies by OS capability)
- ✅ `\![open,scriptbox,...]` / `\![close,scriptbox,...]` use a modeless input window.
- ⚠️ `\![open,textareabox,...]` / `\![close,textareabox,...]` support multiline input and SHIORI notifications. The input overlays `balloonc5` or the selected input image. When that image is unavailable, the editor uses the speaking character's current balloon, `validrect`, and text styling. Buttons use the standard AppKit controls. [UKADOC](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#bang-open-textareabox-ID)

## Property operations

- ✅ `%property[...]` expansion
- ✅ `\![get,property,key]`
- ✅ `\![set,property,key,value]`

## Window and visual-effect commands

- ✅ `\![move,...]` (named and legacy positional syntax, `fix` per-axis retention, anchors, duration, method, scope, and `--wait`)
- ✅ `\![moveasync,...]` (queued and running animations can be canceled with `\![moveasync,cancel]`; `fix` is supported in legacy syntax)
- ✅ `\![set,scaling,...]` (uniform/non-uniform scaling, duration, named options, and `--wait`)
- ✅ `\![set,alpha,...]` (0–100 value, negative redraw-only behavior, duration, named options, and `--wait`)
- ⚠️ `\![set,zorder,...]` (scope ordering and reset are implemented; complex multi-window UI combinations still need real-shell verification)
- ⚠️ `\![set,sticky-window,...]` (grouping, relative offsets, drag following, and reset are implemented; complex multi-window UI combinations still need real-shell verification)

The runtime behavior above is covered by unit/regression tests. Visual equivalence against a real shell remains an integration verification item; see `docs/AUDITS_TODO.md`.

Scripts written for older Ourin builds can use `\p[23]`, `\s[10]`, `\b[20]`, and `\w[10]` to retain their former multi-digit arguments. The unbracketed forms now consume one digit and leave the following digits in the text. Use `\b[-1]` for a negative balloon ID.
