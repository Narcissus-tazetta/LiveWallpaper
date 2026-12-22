/// JavaScript that every script context runs before the script itself.
enum EngineScripts {
    /// Evaluates to setup(isModule, names, codes, errors), which returns
    /// [run, TypeError, RangeError]. It runs before `bootstrap`, so it keeps the
    /// intrinsics the scripts lose (Function, Promise) and does not depend on anything a
    /// script later replaces.
    ///
    /// run(input, length) decodes the tagged tree SceneScriptInput writes, calls
    /// update(context) and returns the result as the tagged tree SceneScriptOutputReader
    /// reads. The result is serialized with JSON.stringify's rules (toJSON, getters,
    /// wrapper objects, omitted values, cycles), in one pass, so a getter runs once.
    static let runtime = #"""
    (function () {
    'use strict';
    const FunctionConstructor = Function;
    const objectKeys = Object.keys, getPrototypeOf = Object.getPrototypeOf,
        defineProperty = Object.defineProperty, isArray = Array.isArray,
        reflectApply = Reflect.apply, fromCharCode = String.fromCharCode,
        objectToString = Object.prototype.toString;
    const mathTrunc = Math.trunc, mathFloor = Math.floor, mathMin = Math.min, imul = Math.imul;
    const ObjectPrototype = Object.prototype, PromisePrototype = Promise.prototype;
    const numberValueOf = Number.prototype.valueOf, stringValueOf = String.prototype.valueOf,
        booleanValueOf = Boolean.prototype.valueOf, bigIntValueOf = BigInt.prototype.valueOf;
    const NativeTypeError = TypeError, NativeRangeError = RangeError,
        NativeReferenceError = ReferenceError, NativeBigInt = BigInt, NativeString = String,
        NativeNumber = Number;
    const globalObject = globalThis;
    const scratch = new ArrayBuffer(8), scratchBytes = new Uint8Array(scratch),
        scratchDouble = new Float64Array(scratch);

    // ---- Input --------------------------------------------------------------------
    let input = null, at = 0;
    // Keys and IDs repeat in every frame's input.
    const shortStrings = new Map();
    function readCount() {
        const value = input[at] | (input[at + 1] << 8) | (input[at + 2] << 16) | (input[at + 3] << 24);
        at += 4;
        return value >>> 0;
    }
    function decodeUTF8(start, end) {
        const units = [];
        let i = start;
        while (i < end) {
            const a = input[i++];
            let code;
            if (a < 0x80) code = a;
            else if (a < 0xE0) code = ((a & 0x1F) << 6) | (input[i++] & 0x3F);
            else if (a < 0xF0) { code = ((a & 0x0F) << 12) | ((input[i] & 0x3F) << 6) | (input[i + 1] & 0x3F); i += 2; }
            else {
                code = ((a & 0x07) << 18) | ((input[i] & 0x3F) << 12) | ((input[i + 1] & 0x3F) << 6) | (input[i + 2] & 0x3F);
                i += 3;
                code -= 0x10000;
                units.push(0xD800 + (code >> 10));
                code = 0xDC00 + (code & 0x3FF);
            }
            units.push(code);
        }
        let text = '';
        for (let k = 0; k < units.length; k += 8192) text += reflectApply(fromCharCode, null, units.slice(k, k + 8192));
        return text;
    }
    function readString(length) {
        const start = at, end = at + length;
        at = end;
        let hash = 0x811C9DC5, ascii = true;
        for (let i = start; i < end; i++) {
            const byte = input[i];
            if (byte >= 0x80) { ascii = false; break; }
            hash = imul(hash ^ byte, 16777619);
        }
        if (!ascii) return decodeUTF8(start, end);
        if (length > 48) {
            let text = '';
            for (let k = start; k < end; k += 8192) text += reflectApply(fromCharCode, null, input.subarray(k, mathMin(k + 8192, end)));
            return text;
        }
        hash = (hash ^ length) >>> 0;
        const cached = shortStrings.get(hash);
        if (cached !== undefined && cached.length === length) {
            let same = true;
            for (let i = 0; i < length; i++) if (cached.charCodeAt(i) !== input[start + i]) { same = false; break; }
            if (same) return cached;
        }
        const text = reflectApply(fromCharCode, null, input.subarray(start, end));
        if (shortStrings.size < 4096) shortStrings.set(hash, text);
        return text;
    }
    function decode(depth) {
        if (depth > 512) throw new NativeRangeError('Input is too deeply nested');
        const tag = input[at++];
        if (tag === 3) {
            for (let i = 0; i < 8; i++) scratchBytes[i] = input[at + i];
            at += 8;
            return scratchDouble[0];
        }
        if (tag < 3) return tag === 0 ? null : tag === 2;
        const count = readCount();
        if (tag === 4) return readString(count);
        if (tag === 5) {
            const array = [];
            for (let i = 0; i < count; i++) array[i] = decode(depth + 1);
            return array;
        }
        const object = {};
        for (let i = 0; i < count; i++) {
            const key = readString(readCount());
            const value = decode(depth + 1);
            // What JSON.parse makes of the key: an own property, never the prototype.
            if (key === '__proto__') defineProperty(object, key, {value, writable: true, enumerable: true, configurable: true});
            else object[key] = value;
        }
        return object;
    }
    function guard(context) {
        for (const key of context._missing || []) defineProperty(context, key,
            {get() { throw new Error('Enable the input dependency: ' + key); }, configurable: false});
        delete context._missing;
        return context;
    }

    // ---- Output -------------------------------------------------------------------
    const maximumJSON = 262144;
    let out = new Uint8Array(65536), length = 0, bound = 0, loneSurrogate = false, asText = false;
    const stack = [];
    function reserve(count) {
        if (length + count <= out.length) return;
        let capacity = out.length * 2;
        while (capacity < length + count) capacity *= 2;
        const grown = new Uint8Array(capacity);
        grown.set(out.subarray(0, length));
        out = grown;
    }
    function putCount(count) {
        out[length] = count & 0xFF; out[length + 1] = (count >>> 8) & 0xFF;
        out[length + 2] = (count >>> 16) & 0xFF; out[length + 3] = (count >>> 24) & 0xFF;
        length += 4;
    }
    function patchCount(position, count) {
        out[position] = count & 0xFF; out[position + 1] = (count >>> 8) & 0xFF;
        out[position + 2] = (count >>> 16) & 0xFF; out[position + 3] = (count >>> 24) & 0xFF;
    }
    // UTF-8 after a u32 byte length; `bound` grows by the JSON text it stands for.
    function putText(text) {
        const count = text.length;
        reserve(4 + count * 3);
        const start = length;
        length += 4;
        let extra = 2;
        for (let i = 0; i < count; i++) {
            let code = text.charCodeAt(i);
            if (code < 0x80) {
                out[length++] = code;
                if (code < 0x20) extra += 5;
                else if (code === 0x22 || code === 0x5C) extra += 1;
            } else if (code < 0x800) {
                out[length++] = 0xC0 | (code >> 6); out[length++] = 0x80 | (code & 0x3F);
            } else if (code >= 0xD800 && code <= 0xDFFF) {
                const next = i + 1 < count ? text.charCodeAt(i + 1) : 0;
                if (code <= 0xDBFF && next >= 0xDC00 && next <= 0xDFFF) {
                    code = 0x10000 + ((code - 0xD800) << 10) + (next - 0xDC00);
                    i++;
                    out[length++] = 0xF0 | (code >> 18); out[length++] = 0x80 | ((code >> 12) & 0x3F);
                    out[length++] = 0x80 | ((code >> 6) & 0x3F); out[length++] = 0x80 | (code & 0x3F);
                } else {
                    // JSONSerialization rejects the escape JSON.stringify writes for it.
                    loneSurrogate = true;
                    out[length++] = 0xEF; out[length++] = 0xBF; out[length++] = 0xBD;
                }
            } else {
                out[length++] = 0xE0 | (code >> 12); out[length++] = 0x80 | ((code >> 6) & 0x3F);
                out[length++] = 0x80 | (code & 0x3F);
            }
        }
        patchCount(start, length - start - 4);
        bound += length - start - 4 + extra;
    }
    function putDouble(value) {
        scratchDouble[0] = value;
        for (let i = 0; i < 8; i++) out[length + i] = scratchBytes[i];
        length += 8;
    }
    // JSONSerialization reads integral JSON text as Int64 and the rest as Double.
    function putNumber(value) {
        reserve(9);
        if (!(value - value === 0)) { out[length++] = 0; bound += 4; return; }
        if (value === mathTrunc(value)) {
            if (value < 9007199254740992 && value > -9007199254740992) {
                out[length++] = 3;
                const high = mathFloor(value / 4294967296), low = value - high * 4294967296;
                patchCount(length, low); patchCount(length + 4, high);
                length += 8;
                let digits = value <= 0 ? 1 : 0;
                for (let rest = value; rest !== 0; rest = mathTrunc(rest / 10)) digits++;
                bound += digits;
                return;
            }
            if (value < 9223372036854775808 && value > -9223372036854775808) {
                // Past 2^53 the text holds the shortest digits, which need not equal the double.
                let digits = NativeBigInt(NativeString(value));
                if (digits < 0n) digits += 18446744073709551616n;
                out[length++] = 3;
                for (let i = 0; i < 8; i++) { out[length++] = NativeNumber(digits & 0xFFn); digits >>= 8n; }
                bound += 21;
                return;
            }
            // JSONSerialization reads these digits as an unsigned or decimal number,
            // which the tree cannot hold: the result goes over as JSON text instead.
            if (value < 1e21 && value > -1e21) asText = true;
        }
        out[length++] = 4;
        putDouble(value);
        bound += 25;
    }
    // JSON.stringify's SerializeJSONProperty for `value` read from holder[key].
    // Returns false where stringify leaves the value out.
    function put(value, key, depth) {
        if (typeof value === 'object' && value !== null || typeof value === 'bigint') {
            const toJSON = value.toJSON;
            if (typeof toJSON === 'function') value = reflectApply(toJSON, value, [typeof key === 'number' ? NativeString(key) : key]);
        }
        switch (typeof value) {
        case 'number': putNumber(value); return true;
        case 'string': reserve(1); out[length++] = 5; putText(value); return true;
        case 'boolean': reserve(1); out[length++] = value ? 2 : 1; bound += value ? 4 : 5; return true;
        case 'bigint': throw new NativeTypeError('BigInt value can\'t be serialized in JSON');
        case 'object':
            if (value === null) { reserve(1); out[length++] = 0; bound += 4; return true; }
            break;
        default:
            return false;
        }
        if (isArray(value)) {
            if (stack.includes(value)) throw new NativeTypeError('circular reference');
            stack.push(value);
            const count = value.length;
            reserve(5);
            out[length++] = 6;
            putCount(count);
            bound += count > 0 ? count + 1 : 2;
            for (let i = 0; i < count; i++) {
                if (!put(value[i], i, depth + 1)) { reserve(1); out[length++] = 0; bound += 4; }
            }
            stack.pop();
            return true;
        }
        const prototype = getPrototypeOf(value);
        if (prototype !== ObjectPrototype && prototype !== null) {
            // Wrapper objects serialize as their primitive. The tag only picks the
            // candidates: a spoofed Symbol.toStringTag fails the unwrap.
            const unwrap = unwrappers[reflectApply(objectToString, value, [])];
            if (unwrap !== undefined) {
                let ok = true;
                try { reflectApply(unwrap[0], value, []); } catch { ok = false; }
                if (ok) return put(unwrap[1](value), key, depth);
            }
        }
        if (stack.includes(value)) throw new NativeTypeError('circular reference');
        stack.push(value);
        const keys = objectKeys(value);
        reserve(5);
        out[length++] = 7;
        const countAt = length;
        length += 4;
        bound += 2;
        let written = 0;
        for (let i = 0; i < keys.length; i++) {
            const name = keys[i], start = length, before = bound;
            putText(name);
            if (put(value[name], name, depth + 1)) {
                bound += written ? 2 : 1;
                written++;
            } else {
                length = start;
                bound = before;
            }
        }
        patchCount(countAt, written);
        stack.pop();
        return true;
    }
    const unwrappers = {
        '[object Number]': [numberValueOf, value => +value],
        '[object String]': [stringValueOf, value => NativeString(value)],
        '[object Boolean]': [booleanValueOf, value => reflectApply(booleanValueOf, value, [])],
        '[object BigInt]': [bigIntValueOf, value => reflectApply(bigIntValueOf, value, [])],
    };
    const unreadable = new Uint8Array([0x7E]);
    // The JSON text's exact UTF-8 length, from the tree already written.
    function jsonLength(position) {
        let total = 0;
        const view = new DataView(out.buffer);
        function value() {
            const tag = out[position++];
            switch (tag) {
            case 0: case 2: total += 4; return;
            case 1: total += 5; return;
            case 3: total += NativeString(view.getBigInt64(position, true)).length; position += 8; return;
            case 4: total += NativeString(view.getFloat64(position, true)).length; position += 8; return;
            case 5: text(); return;
            case 6: {
                const count = view.getUint32(position, true);
                position += 4;
                total += count > 0 ? count + 1 : 2;
                for (let i = 0; i < count; i++) value();
                return;
            }
            default: {
                const count = view.getUint32(position, true);
                position += 4;
                total += count > 0 ? count * 2 + 1 : 2;
                for (let i = 0; i < count; i++) { text(); value(); }
            }
            }
        }
        function text() {
            const count = view.getUint32(position, true);
            position += 4;
            total += 2;
            for (let i = position; i < position + count; i++) {
                const byte = out[i];
                if (byte === 0x08 || byte === 0x09 || byte === 0x0A || byte === 0x0C || byte === 0x0D || byte === 0x22 || byte === 0x5C) total += 2;
                else total += byte < 0x20 ? 6 : 1;
            }
            position += count;
        }
        value();
        return total;
    }
    // The JSON.stringify text of the tree already written, from its bytes.
    function jsonText() {
        const text = new Uint8Array(jsonLength(1)), view = new DataView(out.buffer);
        let at = 0, position = 1;
        function ascii(string) {
            for (let i = 0; i < string.length; i++) text[at++] = string.charCodeAt(i);
        }
        function value() {
            const tag = out[position++];
            switch (tag) {
            case 0: ascii('null'); return;
            case 1: ascii('false'); return;
            case 2: ascii('true'); return;
            case 3: ascii(NativeString(view.getBigInt64(position, true))); position += 8; return;
            case 4: ascii(NativeString(view.getFloat64(position, true))); position += 8; return;
            case 5: string(); return;
            case 6: {
                const count = view.getUint32(position, true);
                position += 4;
                text[at++] = 0x5B;
                for (let i = 0; i < count; i++) { if (i) text[at++] = 0x2C; value(); }
                text[at++] = 0x5D;
                return;
            }
            default: {
                const count = view.getUint32(position, true);
                position += 4;
                text[at++] = 0x7B;
                for (let i = 0; i < count; i++) {
                    if (i) text[at++] = 0x2C;
                    string();
                    text[at++] = 0x3A;
                    value();
                }
                text[at++] = 0x7D;
            }
            }
        }
        const escapes = { __proto__: null, 0x08: 'b', 0x09: 't', 0x0A: 'n', 0x0C: 'f', 0x0D: 'r', 0x22: '"', 0x5C: '\\' };
        function string() {
            const count = view.getUint32(position, true);
            position += 4;
            text[at++] = 0x22;
            for (const end = position + count; position < end; position++) {
                const byte = out[position], escape = escapes[byte];
                if (escape !== undefined) { text[at++] = 0x5C; ascii(escape); }
                else if (byte < 0x20) ascii('\\u00' + (byte < 0x10 ? '0' : '') + byte.toString(16));
                else text[at++] = byte;
            }
            text[at++] = 0x22;
        }
        value();
        return text;
    }
    function write(result) {
        length = 0;
        bound = 0;
        loneSurrogate = false;
        asText = false;
        stack.length = 0;
        reserve(1);
        out[length++] = 0xFF;
        if (!put(result, '', 0)) throw new NativeTypeError('update(context) must return an array of adjustments');
        if (bound > maximumJSON && jsonLength(1) > maximumJSON) throw new NativeRangeError('Output exceeds 256 KiB or evaluation limit');
        // Not a tree and not JSON: the app reports it as unreadable, as it did the JSON.
        if (loneSurrogate) return unreadable;
        if (asText) return jsonText();
        return out.subarray(0, length);
    }

    // ---- Modules ------------------------------------------------------------------
    const factories = new Map(), modules = new Map();
    // Only names starting with '.' are relative.
    function normalize(base, name) {
        if (name[0] !== '.') return name;
        const slash = base.lastIndexOf('/');
        let directory = slash < 0 ? '' : base.slice(0, slash), rest = name;
        for (;;) {
            if (rest.startsWith('./')) rest = rest.slice(2);
            else if (rest.startsWith('../')) {
                if (directory === '') break;
                const cut = directory.lastIndexOf('/');
                const last = directory.slice(cut + 1);
                if (last === '.' || last === '..') break;
                directory = cut < 0 ? '' : directory.slice(0, cut);
                rest = rest.slice(3);
            } else break;
        }
        return directory === '' ? rest : directory + '/' + rest;
    }
    function load(name) {
        const loaded = modules.get(name);
        if (loaded !== undefined) return loaded.exports;
        const factory = factories.get(name);
        if (factory === undefined) throw new NativeReferenceError('Module is not in this script bundle: ' + name);
        if (typeof factory !== 'function') throw factory;
        const module = {exports: {}};
        modules.set(name, module);
        reflectApply(factory, undefined, [module.exports, specifier => load(normalize(name, specifier)), module]);
        return module.exports;
    }

    return function setup(isModule, names, codes, errors) {
        if (isModule) {
            for (let i = 0; i < names.length; i++) {
                if (errors[i] !== undefined) { factories.set(names[i], new SyntaxError(errors[i])); continue; }
                try {
                    // Module code is strict; the directive shares the first line so line
                    // numbers stay the module's own.
                    factories.set(names[i], new FunctionConstructor('exports', 'require', 'module',
                        '"use strict";' + codes[i] + '\n//# sourceURL=' + names[i]));
                } catch (error) {
                    factories.set(names[i], error);
                }
            }
        }
        let started = false, exports = null;
        function run(bytes, count) {
            input = bytes.subarray(0, count);
            at = 0;
            const context = guard(decode(0));
            let namespace = globalObject;
            if (isModule) {
                if (!started) {
                    started = true;
                    // Module top-level code runs before the first update(context) yet may
                    // read the clock; it sees this frame's input as __lwjsLoadContext.
                    globalObject.__lwjsLoadContext = context;
                    try { exports = load('entry.js'); } finally { delete globalObject.__lwjsLoadContext; }
                }
                namespace = exports;
            }
            const update = namespace.update;
            if (typeof update !== 'function') throw new NativeTypeError('Define function update(context)');
            const result = update(context);
            if (typeof result === 'object' && result !== null && !isArray(result) && getPrototypeOf(result) === PromisePrototype)
                throw new NativeTypeError('Only synchronous update(context) is supported');
            return write(result);
        }
        return [run, NativeTypeError, NativeRangeError];
    };
    })()
    """#

    /// The globals the scripts were written against, without those JavaScriptCore adds.
    static let bootstrap = #"""
    delete globalThis.eval; delete globalThis.Date; delete globalThis.Promise;
    delete globalThis.SharedArrayBuffer; delete globalThis.Atomics;
    delete globalThis.WebAssembly; delete globalThis.Intl; delete globalThis.WeakRef;
    delete globalThis.FinalizationRegistry; delete globalThis.console;
    delete Array.fromAsync;
    // A promise's methods would queue work that runs after update(context) returns.
    for (const name of ['then', 'catch', 'finally']) Object.defineProperty(Object.getPrototypeOf((async () => {})()), name,
        {value() { throw new TypeError('Only synchronous update(context) is supported'); }});
    Object.defineProperty(Object.getPrototypeOf((async () => {})()), 'constructor', {value: undefined});
    Object.defineProperty(Function.prototype, 'constructor', {value: undefined});
    Object.defineProperty(Object.getPrototypeOf(async function(){}), 'constructor', {value: undefined});
    Object.defineProperty(Object.getPrototypeOf(function*(){}), 'constructor', {value: undefined});
    Object.defineProperty(Object.getPrototypeOf(async function*(){}), 'constructor', {value: undefined});
    delete globalThis.Function;
    Math.random = () => { throw new Error('Use random(seed, key) instead of Math.random'); };
    globalThis.random = (seed, key = 0) => {
     let n = (seed | 0) ^ Math.imul(key | 0, 0x9e3779b9);
     n = Math.imul(n ^ (n >>> 16), 0x21f0aaad);
     n = Math.imul(n ^ (n >>> 15), 0x735a2d97);
     return ((n ^ (n >>> 15)) >>> 0) / 4294967296; };
    globalThis.clamp = (v, lo, hi) => Math.min(Math.max(v, lo), hi);
    globalThis.lerp = (a, b, t) => a + (b - a) * t;
    globalThis.smoothstep = (a, b, v) => {let t = clamp((v-a)/(b-a),0,1); return t*t*(3-2*t);};
    globalThis.wave = (phase, cycles = 1, offset = 0) => Math.sin(2*Math.PI*(phase*cycles+offset));
    globalThis.noise = (x, seed=0) => {let i=Math.floor(x),t=x-i; return lerp(random(seed,i),random(seed,i+1),t*t*(3-2*t));};
    globalThis.hsv = (h,s,v,alpha=1) => {h=((h%1)+1)%1; const f=n=>{let k=(n+h*6)%6;
     return v*(1-s*Math.max(0,Math.min(k,4-k,1)));}; return {red:f(5),green:f(3),blue:f(1),alpha};};
    globalThis.fract=x=>x-Math.floor(x);
    globalThis.mod=(x,n)=>((x%n)+n)%n;
    globalThis.mapRange=(v,a,b,c,d)=>lerp(c,d,(v-a)/(b-a));
    globalThis.pingPong=x=>1-Math.abs(mod(x,2)-1);
    globalThis.triangle=x=>1-4*Math.abs(fract(x)-0.5);
    globalThis.pulse=(x,duty=0.5)=>fract(x)<duty?1:0;
    globalThis.hash=s=>{let h=2166136261;for(const c of String(s))h=Math.imul(h^c.codePointAt(0),16777619);return h>>>0;};
    globalThis.ease=(t,kind='smooth')=>{t=clamp(t,0,1);switch(kind){
    case 'linear':return t;case 'smooth':return t*t*(3-2*t);case 'smoother':return t*t*t*(t*(t*6-15)+10);
    case 'inQuad':return t*t;case 'outQuad':return 1-(1-t)**2;case 'inOutQuad':return t<0.5?2*t*t:1-(-2*t+2)**2/2;
    case 'inCubic':return t*t*t;case 'outCubic':return 1-(1-t)**3;case 'inOutCubic':return t<0.5?4*t*t*t:1-(-2*t+2)**3/2;
    case 'inOutSine':return (1-Math.cos(Math.PI*t))/2;case 'outBack':return 1+2.70158*(t-1)**3+1.70158*(t-1)**2;
    case 'outElastic':return t===0||t===1?t:2**(-10*t)*Math.sin((t*10-0.75)*(2*Math.PI/3))+1;
    case 'outBounce':{const n=7.5625,d=2.75;if(t<1/d)return n*t*t;if(t<2/d)return n*(t-=1.5/d)*t+0.75;
    if(t<2.5/d)return n*(t-=2.25/d)*t+0.9375;return n*(t-=2.625/d)*t+0.984375;}
    default:throw new Error('Unknown easing: '+kind);}};
    globalThis.vec={of:(x=0,y=0)=>({x,y}),add:(a,b)=>({x:a.x+b.x,y:a.y+b.y}),sub:(a,b)=>({x:a.x-b.x,y:a.y-b.y}),
    mul:(a,n)=>({x:a.x*n,y:a.y*n}),dot:(a,b)=>a.x*b.x+a.y*b.y,length:a=>Math.hypot(a.x,a.y),
    distance:(a,b)=>Math.hypot(a.x-b.x,a.y-b.y),normalize:a=>{let n=Math.hypot(a.x,a.y);return n?{x:a.x/n,y:a.y/n}:{x:0,y:0};},
    rotate:(a,degrees)=>{let r=degrees*Math.PI/180,c=Math.cos(r),s=Math.sin(r);return {x:a.x*c-a.y*s,y:a.x*s+a.y*c};},
    mix:(a,b,t)=>({x:lerp(a.x,b.x,t),y:lerp(a.y,b.y,t)})};
    globalThis.path={circle:(t,r=1)=>({x:Math.cos(t*2*Math.PI)*r,y:Math.sin(t*2*Math.PI)*r}),
    ellipse:(t,rx=1,ry=0.5)=>({x:Math.cos(t*2*Math.PI)*rx,y:Math.sin(t*2*Math.PI)*ry}),
    lissajous:(t,a=3,b=2,offset=0.25)=>({x:wave(t,a,offset),y:wave(t,b)}),
    bezier:(a,b,c,d,t)=>{let ab=vec.mix(a,b,t),bc=vec.mix(b,c,t),cd=vec.mix(c,d,t);return vec.mix(vec.mix(ab,bc,t),vec.mix(bc,cd,t),t);},
    polyline:(points,t)=>{if(points.length<2)throw new Error('path.polyline needs at least two points');
    let x=clamp(t,0,1)*(points.length-1),i=Math.min(Math.floor(x),points.length-2);return vec.mix(points[i],points[i+1],x-i);}};
    globalThis.color={rgb:(red,green,blue,alpha=1)=>({red,green,blue,alpha}),hsv,
    hex:s=>{s=String(s).replace(/^#/,'');if(!/^(?:[0-9a-f]{6}|[0-9a-f]{8})$/i.test(s))throw new Error('Use #RRGGBB or #RRGGBBAA');
    return {red:parseInt(s.slice(0,2),16)/255,green:parseInt(s.slice(2,4),16)/255,blue:parseInt(s.slice(4,6),16)/255,alpha:s.length===8?parseInt(s.slice(6,8),16)/255:1};},
    mix:(a,b,t)=>({red:lerp(a.red,b.red,t),green:lerp(a.green,b.green,t),blue:lerp(a.blue,b.blue,t),alpha:lerp(a.alpha,b.alpha,t)}),
    alpha:(c,alpha)=>({...c,alpha})};
    globalThis.noise2=(x,y,seed=0)=>{let ix=Math.floor(x),iy=Math.floor(y),u=ease(fract(x)),v=ease(fract(y));
    const r=(a,b)=>random(seed,Math.imul(a,73856093)^Math.imul(b,19349663));return lerp(lerp(r(ix,iy),r(ix+1,iy),u),lerp(r(ix,iy+1),r(ix+1,iy+1),u),v);};
    globalThis.fbm2=(x,y,seed=0,octaves=4)=>{if(!Number.isInteger(octaves)||octaves<1||octaves>8)throw new Error('fbm2 octaves must be 1..8');
    let value=0,total=0,amplitude=1;for(let i=0;i<octaves;i++){value+=noise2(x,y,seed+i)*amplitude;total+=amplitude;x*=2;y*=2;amplitude*=0.5;}return value/total;};
    globalThis.curve=(t,keys)=>{if(keys.length<2)throw new Error('curve needs at least two keys');
    for(let i=0;i<keys.length;i++){let k=keys[i];if(!Number.isFinite(k.time)||!Number.isFinite(k.value)||(i&&k.time<=keys[i-1].time))throw new Error('curve keys must have finite values and increasing times');}
    if(t<=keys[0].time)return keys[0].value;for(let i=1;i<keys.length;i++){let a=keys[i-1],b=keys[i];if(t<=b.time)return lerp(a.value,b.value,ease((t-a.time)/(b.time-a.time),a.ease||'linear'));}return keys[keys.length-1].value;};
    """#

    /// Evaluates in the transformer's own context; `transform(code, name)` returns the
    /// module as a CommonJS function body.
    static let transformer = #"""
    (function () {
    const transform = globalThis.__lwjsSucrase;
    delete globalThis.__lwjsSucrase;
    return (code, name) => transform(code, {
        transforms: ['imports'], filePath: name, disableESTransforms: true, keepUnusedImports: true
    }).code;
    })()
    """#
}
