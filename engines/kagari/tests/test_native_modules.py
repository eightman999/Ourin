#!/usr/bin/env python3
"""Self-authored integration fixtures against the built KAGARI/Lua dylibs.

Usage: python3 engines/kagari/tests/test_native_modules.py --library /path/libkagari.dylib
Does not download ghosts, access the network, or change the clipboard.
"""
import argparse
import ctypes as C
import gzip
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile


def child(library):
    lua = C.CDLL(str(library.parent / 'liblua.5.4.dylib'), mode=C.RTLD_GLOBAL)
    lib = C.CDLL(str(library), mode=C.RTLD_GLOBAL)
    lua.luaL_newstate.restype = C.c_void_p
    for name in ('luaL_openlibs', 'lua_close'):
        getattr(lua, name).argtypes = [C.c_void_p]
    lua.luaL_loadstring.argtypes = [C.c_void_p, C.c_char_p]
    lua.luaL_loadstring.restype = C.c_int
    lua.lua_pcallk.argtypes = [C.c_void_p, C.c_int, C.c_int, C.c_int, C.c_ssize_t, C.c_void_p]
    lua.lua_pcallk.restype = C.c_int
    lua.lua_tolstring.argtypes = [C.c_void_p, C.c_int, C.c_void_p]
    lua.lua_tolstring.restype = C.c_char_p
    lib.ourin_kagari_preload_modules.argtypes = [C.c_void_p, C.c_char_p]
    before = os.getcwd()
    def run(state, code):
        rc = lua.luaL_loadstring(state, code.encode())
        if rc == 0:
            rc = lua.lua_pcallk(state, 0, 0, 0, 0, None)
        if rc:
            raise AssertionError(lua.lua_tolstring(state, -1, None).decode())
        assert os.getcwd() == before, 'module changed host process cwd'
    with tempfile.TemporaryDirectory(prefix='ourin-kagari-modules-') as tmp:
        roots = [Path(tmp).resolve() / name for name in ('one', 'two')]
        # Self-authored POSIX SAORI fixture verifies the actual long-length ABI.
        native_source = Path(tmp) / 'saori.c'
        native_source.write_text('''#include <stdlib.h>
#include <string.h>
int loadu(char *path, long size) { int ok = size > 0 && path[0] == '/'; free(path); return ok; }
int unload(void) { return 1; }
char *request(char *input, long *size) {
free(input); const char *text = "SAORI/1.0 200 OK\\r\\nResult: fixture\\r\\n\\r\\n";
*size = strlen(text); char *out = malloc(*size); memcpy(out, text, *size); return out;
}''')
        native_library = Path(tmp) / 'fixture.dylib'
        subprocess.run(['/usr/bin/clang', '-arch', platform.machine(), '-dynamiclib', str(native_source),
                        '-o', str(native_library)], check=True, timeout=20)
        outside_marker = Path(tmp) / 'os_detect.dll'
        outside_marker.write_bytes(b'MZ')
        states = []
        try:
            for index, root in enumerate(roots):
                (root / 'child').mkdir(parents=True)
                (root / 'tag.txt').write_text(str(index))
                (root / 'snippet.lua').write_text('return 42')
                (root / 'saori/fixture').mkdir(parents=True)
                shutil.copy2(native_library, root / 'saori/fixture/fixture.dylib')
                for name in ('budoux', 'charlotte', 'cocoa', 'kay', 'os_detect', 'mio', 'sharo', 'TexasHoldemUtil'):
                    folder = root / 'saori' / name
                    folder.mkdir()
                    (folder / (name + '.dll')).write_bytes(b'MZ')
                mahjong = root / 'saori/MahjongUtil'
                mahjong.mkdir()
                (mahjong / 'MahjongUtilCustom.dll').write_bytes(b'MZ')
                (mahjong / 'MahjongUtil.dll').write_bytes(b'MZ')
                (root / 'saori/budoux/model.json').write_text(
                    json.dumps({'UW3': {['甲', '乙'][index]: 10}}), encoding='utf-8')
                model = {'甲': (1, 0), '乙': ((0, 1) if index == 0 else (-1, 0)), '丙': (1, 1)}
                words = ''.join(word + '\n' + '\n'.join(map(str, values)) + '\n' + '0\n' * 298
                                for word, values in model.items())
                compressed = gzip.compress(words.encode())
                for name, content in [('word2vec', compressed), ('truncated', compressed[:-4])]:
                    folder = root / 'saori' / name
                    folder.mkdir()
                    (folder / 'saori_word2vec.dll').write_bytes(b'MZ')
                    (folder / 'data.gz').write_bytes(content)
                if index == 1:
                    shutil.copy2(native_library, root / 'saori/os_detect/os_detect.dylib')
                state = lua.luaL_newstate(); states.append(state)
                lua.luaL_openlibs(state)
                lib.ourin_kagari_preload_modules(state, str(root).encode())
                run(state, f'''
                    local f = assert(io.open('tag.txt')); assert(f:read('*a') == '{index}'); f:close()
                    assert(dofile('snippet.lua') == 42)
                    assert(assert(loadfile('snippet.lua'))() == 42)
                    assert(io.lines('tag.txt')() == '{index}')
                    local lc = require('luachild')
                    local found = false
                    for name in lc.dir('.') do if name.name == 'tag.txt' then found = true end end
                    assert(found)
                    assert(lc.chdir('child'))
                    assert(lc.currentdir() == {json.dumps(str(root / 'child'))})
                    local r, w = lc.pipe()
                    local p = assert(lc.spawn{{'/bin/pwd', stdout=w}})
                    w:close(); assert(r:read('*l') == lc.currentdir()); r:close(); p:wait()
                    assert(lc.chdir('..'))
                    assert(not lc.chdir('does-not-exist'))
                ''')
            # Alternate two live states: neither can inherit the other's root.
            for _ in range(5):
                for index, state in enumerate(states):
                    run(state, f"local f=assert(io.open('tag.txt')); assert(f:read('*a')=='{index}'); f:close()")
            run(states[0], f'''
                local module = require('saori_universal.native')({json.dumps(str(Path(tmp) / 'fixture.dll'))})
                assert(module:load({json.dumps(str(roots[0]))}))
                assert(module:request('EXECUTE SAORI/1.0\\r\\n\\r\\n'):find('Result: fixture'))
                assert(module:unload()); assert(module:unload())
                assert(module:request('EXECUTE SAORI/1.0\\r\\n\\r\\n'):find('503'))
            ''')
            run(states[0], r'''
                local module = require('saori_universal.native')('saori\\fixture\\fixture.dll')
                assert(module:load(require('luachild').currentdir()))
                assert(module:request('EXECUTE SAORI/1.0\r\n\r\n'):find('Result: fixture'))
                assert(module:unload())
            ''')
            # Exercise the factory and its per-module models through the real Lua C API.
            for index, state in enumerate(states):
                run(state, rf'''
                    local native = require('saori_universal.native')
                    local module = native('saori\\budoux\\budoux.dll')
                    assert(module:load('saori\\budoux\\budoux.dll'))
                    assert(module:request('GET Version SAORI/1.0\r\n\r\n'):find('204 No Content', 1, true))
                    local text = '甲乙'
                    local utf = 'EXECUTE SAORI/1.0\r\nArgument1: 0\r\nArgument0: '..text..'\r\n\r\n'
                    local cp932 = assert(require('iconv').new('CP932', 'UTF-8')):iconv(text)
                    local legacy = 'EXECUTE SAORI/1.0\r\nCharset: Shift_JIS\r\nArgument0: '..cp932..'\r\n\r\n'
                    local response = module:request(utf)
                    assert(response == module:request(legacy))
                    assert(response:find('Result: {2 - index}', 1, true))
                    assert(response:find('Value0: {["甲", "甲乙"][index]}\r\n', 1, true))
                    assert(module:request('EXECUTE SAORI/1.0\r\n\r\n'):find('400'))
                    assert(module:request('EXECUTE SAORI/1.0\r\nArgument999: a\r\n\r\n'):find('400'))
                    local osdetect = native('saori/os_detect/os_detect.dll')
                    assert(osdetect:load(require('luachild').currentdir()))
                    local os = osdetect:request('EXECUTE SAORI/1.0\r\nArgument0: getOSName\r\n\r\n')
                    assert(os:find('Result: {["Darwin", "fixture"][index]}', 1, true))
                    local outside = native({json.dumps(str(outside_marker))})
                    assert(not outside:load('.'))
                    assert(module:unload())
                    assert(module:request(utf):find('503'))
                    assert(module:load('.'))
                    assert(module:request(utf) == response)
                ''')
                run(state, rf'''
                    local native = require('saori_universal.native')
                    local words = native('saori/word2vec/saori_word2vec.dll')
                    local truncated = native('saori/truncated/saori_word2vec.dll')
                    local sleep = require('socket.core').sleep
                    local function request(saori, ...)
                        local headers = {{'EXECUTE SAORI/1.0'}}
                        for i, value in ipairs(table.pack(...)) do
                            headers[#headers+1] = 'Argument'..(i-1)..': '..value
                        end
                        return saori:request(table.concat(headers, '\r\n')..'\r\n\r\n')
                    end
                    local function result(saori, ...)
                        return request(saori, ...):match('Result: ([^\r\n]+)')
                    end
                    local function ready(saori)
                        for _ = 1, 1000 do
                            local status = result(saori, 'available')
                            if status ~= 'loading' then return status end
                            sleep(0.001)
                        end
                    end
                    assert(words:load('.') and truncated:load('.'))
                    assert(ready(words) == 'true' and ready(truncated) == 'false')
                    assert(tonumber(result(words, 'similarity', '甲', '甲')) == 1)
                    assert(tonumber(result(words, 'similarity', '甲', '乙')) == {-index})
                    assert(tonumber(result(words, 'similarity', '乙', '甲')) == {-index})
                    assert(tonumber(result(words, 'similarity', '甲', '未知')) == 0)
                    assert(tonumber(result(words, 'similarity_ex', 1, '+丙', 2, '+甲', '+乙')) == {1-index})
                    assert(tonumber(result(words, 'similarity_ex', 2, '+甲', '-甲', 1, '+甲')) == 0)
                    assert(request(words, 'similarity_ex', 2, '+甲'):find('400 Bad Request', 1, true))
                    assert(request(words, 'similarity_ex', 1, '甲', 1, '+乙'):find('400 Bad Request', 1, true))
                    assert(request(truncated, 'similarity', '甲', '乙'):find('503 Service Unavailable', 1, true))
                    assert(words:unload() and truncated:unload())
                    assert(words:load('.') and ready(words) == 'true' and words:unload())
                ''')
            run(states[0], r'''
                local native = require('saori_universal.native')
                local poker = native('saori/TexasHoldemUtil/TexasHoldemUtil.dll')
                assert(poker:load('.'))
                local hand = poker:request('EXECUTE SAORI/1.0\r\nArgument0: hand\r\nArgument1: S1\r\nArgument2: H1\r\n\r\n')
                assert(hand:find('Result: 2\r\nValue0: 14', 1, true))
                local game = native('saori/mio/mio.dll')
                assert(game:load('.'))
                local init = game:request('EXECUTE SAORI/1.0\r\nArgument0: init\r\n\r\n')
                assert(init:find('200 OK', 1, true))
                local next = game:request('EXECUTE SAORI/1.0\r\nArgument0: teban\r\n\r\n')
                assert(next:find('200 OK', 1, true))

                local cocoa = native('saori\\cocoa\\cocoa.dll')
                assert(cocoa:load('.'))
                assert(cocoa:request('GET Version SAORI/1.0\r\n\r\n'):find('204 No Content', 1, true))
                local function othello(command, ...)
                    local request = 'EXECUTE SAORI/1.0\r\nCharset: Shift_JIS\r\nArgument0: '..command..'\r\n'
                    for index, argument in ipairs({...}) do
                        request = request..'Argument'..index..': '..argument..'\r\n'
                    end
                    return cocoa:request(request..'\r\n')
                end
                assert(othello('init'):find('200 OK', 1, true))
                local moves = othello('genMoves')
                assert(moves:find('Result: 4\r\nValue0: 3,2\r\nValue1: 2,3\r\nValue2: 5,4\r\nValue3: 4,5\r\n', 1, true))
                assert(othello('put', 2, 3):find('200 OK', 1, true))
                local board = othello('board')
                local stones = board:match('Result: ([0-2,]+)')
                assert(#stones == 127)
                local _, black = stones:gsub('1', '')
                local _, white = stones:gsub('2', '')
                assert(black == 4 and white == 1)
                local coord, reported, score = othello('move', 9):match('Result: (%d,%d)\r\nValue0: (%d,%d)\r\nValue1: (-?%d+)')
                assert(coord == reported and tonumber(score) and othello('board') == board)
                assert(othello('teban'):find('Result: White', 1, true))

                local mahjong = native('saori\\MahjongUtil\\MahjongUtilCustom.dll')
                assert(mahjong:load('saori\\MahjongUtil\\'))
                local function shanten(tehai)
                    return mahjong:request('EXECUTE SAORI/1.0\r\nCharset: Shift_JIS\r\nArgument0: shanten_normal\r\n'
                                           ..'Argument1: '..tehai..'\r\n\r\n')
                end
                assert(shanten('1m9m1p9p1s9s1z2z3z4z5z6z7z7z') == 'SAORI/1.0 200 OK\r\nCharset: UTF-8\r\n'
                    ..'Result: 7\r\nValue0: 7z7z,1m,9m,1p,9p,1s,9s,1z,2z,3z,4z,5z,6z\r\n\r\n')
                assert(shanten('1m8z') == 'SAORI/1.0 400 Bad Request\r\n\r\n')
                assert(not native('saori\\MahjongUtil\\MahjongUtil.dll'):load('.'))

                local sharo = native('saori\\sharo\\sharo.dll')
                assert(sharo:load('.'))
                local function gomoku(command, arguments)
                    return sharo:request('EXECUTE SAORI/1.0\r\nArgument0: '..command..'\r\n'..(arguments or '')..'\r\n')
                end
                assert(gomoku('init'):find('204 No Content', 1, true))
                assert(gomoku('genHits'):find('Result: 225\r\nValue0: 0,0', 1, true))
                assert(gomoku('put', 'Argument1: 7\r\nArgument2: 7\r\n'):find('Result: True\r\n', 1, true))
                assert(gomoku('teban'):find('Result: White\r\n', 1, true))
                local boardBefore = gomoku('board')
                local move, echoed = gomoku('search', 'Argument1: 1000\r\n'):match('Result: (%d+,%d+)\r\nValue0: (%d+,%d+)')
                assert(move and move == echoed and move ~= '7,7' and gomoku('board') == boardBefore)

                local charlotte = native('saori\\charlotte\\charlotte.dll')
                assert(charlotte:load('.'))
                local function quoridor(command, arguments)
                    return charlotte:request('EXECUTE SAORI/1.0\r\nArgument0: '..command..'\r\n'..(arguments or '')..'\r\n')
                end
                assert(quoridor('init', 'Argument1: 4\r\n'):find('204 No Content', 1, true))
                assert(quoridor('isGameOver'):find('Result: False', 1, true))
                assert(quoridor('genMoves'):find('Result: 3\r\nValue0: 3,8\r\nValue1: 5,8\r\nValue2: 4,7', 1, true))
                assert(quoridor('move', 'Argument1: 4\r\nArgument2: 7\r\n'):find('Result: True', 1, true))
                assert(quoridor('teban'):find('Result: Player2', 1, true))

                local kay = native('saori\\kay\\kay.dll')
                local otherKay = native('saori\\kay\\kay.dll')
                assert(kay:load('.') and otherKay:load('.'))
                local function backgammon(module, command, ...)
                    local wire = 'EXECUTE SAORI/1.0\r\nArgument0: '..command..'\r\n'
                    for i, value in ipairs({...}) do
                        wire = wire..'Argument'..i..': '..value..'\r\n'
                    end
                    return module:request(wire..'\r\n')
                end
                assert(backgammon(kay, 'init'):find('204 No Content', 1, true))
                assert(backgammon(otherKay, 'init'):find('204 No Content', 1, true))
                local opening = backgammon(kay, 'search', 20000, 6, 1)
                local from1, die1, from2, die2 = opening:match('Value0: (%d+),(%d+)\r\nValue1: (%d+),(%d+)')
                assert(tonumber(from1) > 0 and tonumber(from2) > 0 and tonumber(die1) + tonumber(die2) == 7)
                assert(opening:find('Value2: 0,0\r\nValue3: 0,0\r\n', 1, true))
                assert(backgammon(kay, 'move', from1, die1, 25, 6, 0, 0, 0, 0):find('Result: False', 1, true))
                assert(backgammon(kay, 'search', 20000, 6, 1) == opening)
                assert(backgammon(kay, 'move', from1, die1, from2, die2, 0, 0, 0, 0):find('Result: True', 1, true))
                assert(backgammon(otherKay, 'search', 20000, 6, 1) == opening)
            ''')
            run(states[0], r'''
                -- Legacy ghost wrappers omit internal_allocator; that must not
                -- crash configure(). Exercise a real worker and a Linda queue.
                local core = require('lanes.core')
                core.configure{nb_keepers=1, shutdown_timeout=0.25,
                               with_timers=false, track_lanes=false, verbose_errors=false}
                local queue = core.linda()
                assert(queue:send('answer', 42))
                local key, value = queue:receive(0, 'answer')
                assert(key == 'answer' and value == 42)
                local worker = core.lane_new(function(n)
                    local f = assert(io.open('tag.txt')); local tag = f:read('*a'); f:close()
                    assert(require('lua-utf8').len('桜鈴') == 2)
                    return n * 2, tag
                end, '*', nil, nil, nil, nil, nil, 21)
                local answer, tag = worker:join(5)
                assert(answer == 42 and tag == '0')
                local utf = require('lua-utf8'); assert(utf.len('桜鈴') == 2)
                local iconv = require('iconv')
                local cp = assert(iconv.new('CP932', 'UTF-8')):iconv('桜鈴')
                assert(assert(iconv.new('UTF-8', 'CP932')):iconv(cp) == '桜鈴')
                local no, err = assert(iconv.new('UTF-8', 'UTF-8')):iconv(string.char(255))
                assert(no == nil and err == 2)
                local socket = require('socket.core'); assert(type(socket.gettime()) == 'number')
                assert(require('mime.core').b64('hello') == 'aGVsbG8=')
                local lpeg = require('lpeg'); assert(lpeg.match(lpeg.P('hello'), 'hello') == 6)
                assert(type(require('clipboard').set) == 'function') -- no live clipboard write
                local rand = require('rand.native'); local a, b = rand(123), rand(123)
                for i=1,100 do local n=a(); assert(n==b() and n>=0 and n<2^32) end
                local n=a:uniform(7); assert(n>=0 and n<7)
                assert(type(a:normal_distribution(0, 1)) == 'number')
                assert(not pcall(function() a:uniform(-1) end))
                local saori = require('saori_universal.native')('missing.dll')
                assert(saori:load('.') == false)
                assert(saori:request('EXECUTE SAORI/1.0\r\n\r\n'):find('503'))
                assert(saori:unload())
                local lc, fh = require('luachild'), require('fh')
                local r,w=lc.pipe(); assert(fh.blocking(r,false)); assert(not fh.readable(r))
                w:write('x'); w:flush(); assert(fh.readable(r)); assert(r:read(1)=='x')
                r:close(); w:close(); assert(not pcall(fh.readable,r))
            ''')
        finally:
            for state in states: lua.lua_close(state)
        assert os.getcwd() == before
        # Exercise the actual KAGARI ABI, including two simultaneous instances.
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
        from verify_kagari_mosu import Kagari
        api = Kagari(library)
        ids = []
        source = '''local lc=require('luachild')
return {load=function() return true end,
unload=function() return true end,
request=function()
local f=assert(io.open('tag.txt')); local text=f:read('*a'); f:close()
assert(lc.chdir('child')); assert(lc.chdir('..'))
return 'SHIORI/3.0 200 OK\\r\\nValue: '..text..'\\r\\n\\r\\n' end}'''
        for root in roots:
            (root / 'index.lua').write_text(source)
            instance = api.load(root); assert instance >= 0; ids.append(instance)
            assert os.getcwd() == before
        try:
            for _ in range(5):
                for index, instance in enumerate(ids):
                    assert f'Value: {index}\r\n' in api.request(instance, 'OnBoot')
                    assert os.getcwd() == before
        finally:
            for instance in ids: assert api.lib.kagari_unload(instance)
        assert os.getcwd() == before
        bad = Path(tmp) / 'invalid'; bad.mkdir(); (bad / 'index.lua').write_text('error("expected")')
        assert api.load(bad) < 0
        assert os.getcwd() == before
    print(json.dumps({'status': 'pass', 'architecture': platform.machine(),
                      'checks': ['two_lua_roots', 'two_kagari_instances', 'host_cwd_unchanged', 'child_spawn_cwd',
                                 'relative_io', 'native_modules', 'lanes_legacy_settings_and_worker',
                                 'native_saori_abi', 'per_ghost_builtin_saori', 'builtin_saori_charset',
                                 'native_saori_precedence', 'cocoa_saori', 'connect6_saori', 'texas_holdem_saori', 'word2vec_saori',
                                 'mahjong_util_saori', 'sharo_saori', 'charlotte_saori', 'kay_saori',
                                 'missing_saori', 'load_failure_cwd']}))

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--library', type=Path, required=True)
    parser.add_argument('--child', action='store_true')
    args = parser.parse_args()
    if args.child:
        child(args.library.resolve())
    else:
        subprocess.run(['/usr/bin/arch', '-' + platform.machine(), sys.executable, __file__,
                        '--library', str(args.library.resolve()), '--child'], check=True, timeout=30,
                       env={**os.environ, 'PYTHONDONTWRITEBYTECODE': '1'})
