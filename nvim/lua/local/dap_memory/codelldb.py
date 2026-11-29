# Helpers injected into codelldb's embedded Python (via the `/py` expression prefix) by backends.lua.
# Every entry point stores its JSON result under a fresh token and returns "token:length"; Lua then
# fetches it with chunk(), base64-encoded, because codelldb truncates evaluation results at 1024
# characters. Tokens keep concurrent calls (overlapping refreshes) from clobbering each other.
import base64
import bisect
import json
import types

import lldb

_st = {}
_LIMIT = 1 << 53  # Lua numbers are doubles


def _ok(a):
    return a is not None and a != lldb.LLDB_INVALID_ADDRESS and 0 < a < _LIMIT


def _out(obj):
    token = _st['next'] = _st.get('next', 0) + 1
    _st[token] = base64.b64encode(json.dumps(obj).encode()).decode()
    return '%d:%d' % (token, len(_st[token]))


def chunk(token, i, n):
    s = _st[token]
    if i + n >= len(s):
        del _st[token]  # last chunk
    return 'B' + s[i:i + n]  # prefix: codelldb shows '' as "<not available>"


def _sym(t, a):
    """[text, is_symbol] for address `a`: `name+0xoff`, or the module/section as a fallback."""
    sa = t.ResolveLoadAddress(a)
    for s in (sa.GetSymbol(), sa.GetFunction()):
        if s.IsValid() and s.GetName():
            start = s.GetStartAddress().GetLoadAddress(t)
            off = a - start if _ok(start) else 0
            return [s.GetName() + ('+0x%x' % off if off > 0 else ''), True]
    if sa.GetSection().IsValid():
        return ['%s %s' % (sa.GetModule().GetFileSpec().GetFilename(), sa.GetSection().GetName()), False]
    return ['', False]


def symbolize(addrs):
    return _out({h: _sym(lldb.target, int(h, 16)) for h in addrs.split(',') if h})


def _value_addr(v):
    """The address an expression's *value* refers to: pointee for pointers, value for integers."""
    t = v.GetType().GetCanonicalType()
    tc = t.GetTypeClass()
    if tc & lldb.eTypeClassReference:
        return v.Dereference().GetLoadAddress()
    if tc & (lldb.eTypeClassPointer | lldb.eTypeClassBuiltin | lldb.eTypeClassEnumeration):
        return v.GetValueAsUnsigned()
    if (t.GetName() or '')[:1] in ('&', '*') and v.GetChildAtIndex(0).IsValid():
        return v.GetChildAtIndex(0).GetValueAsUnsigned()  # Rust fat pointers (&str, &[T], &dyn Trait)
    return v.GetLoadAddress()


def resolve(expr_b64, mode):
    expr = base64.b64decode(expr_b64).decode().strip()
    f, t = lldb.frame, lldb.target
    want_loc = mode == 'location' or expr.startswith('&')
    expr = expr.lstrip('&').strip()
    cands, seen = [], set()

    def add(label, a, decl=None):
        if _ok(a) and a not in seen:
            seen.add(a)
            path = ''
            if decl is not None and decl.IsValid() and decl.GetFileSpec().IsValid():
                path = '%s:%d' % (decl.GetFileSpec().fullpath, decl.GetLine())
            cands.append([label, '%x' % a, path])

    def addr_of(v):
        return v.GetLoadAddress() if want_loc else _value_addr(v)

    frame_ok = f is not None and f.IsValid()
    if frame_ok and expr.startswith('$') and f.FindRegister(expr[1:]).IsValid():
        add(expr, f.FindRegister(expr[1:]).GetValueAsUnsigned())
        return _out(cands)
    if frame_ok:
        v = f.GetValueForVariablePath(expr)
        if v.IsValid() and v.GetError().Success():
            add(expr, addr_of(v.GetNonSyntheticValue()))
            if cands:
                return _out(cands)
    for v in t.FindGlobalVariables(expr, 20):
        add(v.GetName(), addr_of(v.GetNonSyntheticValue()), v.GetDeclaration())
    for sc in t.FindFunctions(expr):
        fn = sc.GetFunction()
        if fn.IsValid():
            add(fn.GetName(), fn.GetStartAddress().GetLoadAddress(t), fn.GetStartAddress().GetLineEntry())
        elif sc.GetSymbol().IsValid():
            add(sc.GetSymbol().GetName(), sc.GetSymbol().GetStartAddress().GetLoadAddress(t))
    if not cands:
        for sc in t.FindSymbols(expr):
            if sc.GetSymbol().IsValid():
                add(sc.GetSymbol().GetName(), sc.GetSymbol().GetStartAddress().GetLoadAddress(t))
    if not cands and frame_ok:
        v = f.EvaluateExpression(expr)
        if v.IsValid() and v.GetError().Success():
            add(expr, addr_of(v))
    return _out(cands)


def variables(maxdepth, maxn):
    """[hexaddr, size, path, depth] for every local/arg/static of the frame and their fields."""
    out, seen = [], set()
    leaf = (lldb.eTypeClassPointer | lldb.eTypeClassReference | lldb.eTypeClassBuiltin |
            lldb.eTypeClassFunction | lldb.eTypeClassEnumeration)

    def walk(v, path, depth):
        if len(out) >= maxn or not v.IsValid() or not _ok(v.GetLoadAddress()) or v.GetByteSize() <= 0:
            return
        out.append(['%x' % v.GetLoadAddress(), v.GetByteSize(), path, depth])
        tc = v.GetType().GetCanonicalType().GetTypeClass()
        if depth >= maxdepth or tc & leaf:
            return
        for i in range(min(v.GetNumChildren(), 32)):
            c = v.GetChildAtIndex(i)
            named = c.GetName() and not tc & lldb.eTypeClassArray
            walk(c, path + '.' + c.GetName() if named else '%s[%d]' % (path, i), depth + 1)

    f = lldb.frame
    if f is not None and f.IsValid():
        for v in f.GetVariables(True, True, True, True):
            if (v.GetName(), v.GetLoadAddress()) not in seen:
                seen.add((v.GetName(), v.GetLoadAddress()))
                walk(v.GetNonSyntheticValue(), v.GetName(), 0)
    return _out(out)


_SYMTYPES = (lldb.eSymbolTypeCode, lldb.eSymbolTypeData, lldb.eSymbolTypeResolver)


def _symtab(t):
    """Sorted (addresses, names) of all code/data symbols; rebuilt when modules or the process change."""
    key = (t.GetNumModules(), t.GetProcess().GetProcessID())
    if _st.get('symkey') != key:
        entries = sorted((s.GetStartAddress().GetLoadAddress(t), s.GetName())
                         for m in t.module_iter() for s in m
                         if s.GetType() in _SYMTYPES and s.GetName())
        entries = [e for e in entries if _ok(e[0])]
        _st['symtab'] = ([e[0] for e in entries], [e[1] for e in entries])
        _st['symkey'] = key
    return _st['symtab']


def locations(start, length):
    """Symbols starting inside [start, start + length), plus the symbol containing `start`."""
    t = lldb.target
    addrs, names = _symtab(t)
    i, j = bisect.bisect_left(addrs, start), bisect.bisect_left(addrs, start + length)
    out = []
    for k in range(i, min(j, i + 500)):
        if not out or out[-1][0] != '%x' % addrs[k]:
            out.append(['%x' % addrs[k], names[k]])
    first = _sym(t, start)
    return _out({'s': out, 'first': first[0] if first[1] else ''})


lldb._nvmem = types.SimpleNamespace(chunk=chunk, symbolize=symbolize, resolve=resolve,
                                    variables=variables, locations=locations)
