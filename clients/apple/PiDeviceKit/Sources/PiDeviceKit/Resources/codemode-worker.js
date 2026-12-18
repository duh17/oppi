(()=>{function X(i,e){let t=0,r=0;for(;r<i.length;){let s=i.charCodeAt(r),n=1;if(s>=55296&&s<=56319&&r+1<i.length){let a=i.charCodeAt(r+1);a>=56320&&a<=57343&&(s=65536+(s-55296<<10)+(a-56320),n=2)}s>=55296&&s<=57343&&(s=65533);let o=s<128?1:s<2048?2:s<65536?3:4;if(t+o>e.length)break;o===1?e[t++]=s:o===2?(e[t++]=192|s>>6,e[t++]=128|s&63):o===3?(e[t++]=224|s>>12,e[t++]=128|s>>6&63,e[t++]=128|s&63):(e[t++]=240|s>>18,e[t++]=128|s>>12&63,e[t++]=128|s>>6&63,e[t++]=128|s&63),r+=n}return{read:r,written:t}}function ue(i){let e=new Uint8Array(i.length*3);return e.slice(0,X(i,e).written)}var H=class{encoding="utf-8";encode(e=""){return ue(String(e))}encodeInto(e,t){return X(String(e),t)}};function fe(i){if(i==null)return new Uint8Array(0);if(i instanceof Uint8Array)return i;if(i instanceof ArrayBuffer)return new Uint8Array(i);if(ArrayBuffer.isView(i))return new Uint8Array(i.buffer,i.byteOffset,i.byteLength);throw new TypeError("TextDecoder.decode takes an ArrayBuffer or a view of one")}var I=class{encoding="utf-8";fatal;ignoreBOM;#e;#t=!1;constructor(e="utf-8",t){if(!/^\s*(utf-?8|unicode-1-1-utf-8)\s*$/i.test(e))throw new RangeError(`unsupported encoding ${e}`);this.fatal=t?.fatal===!0,this.ignoreBOM=t?.ignoreBOM===!0}decode(e,t){let r=t?.stream===!0,s=fe(e);if(this.#e){let l=new Uint8Array(this.#e.length+s.length);l.set(this.#e),l.set(s,this.#e.length),s=l,this.#e=void 0}let n=0;if(!this.#t&&!this.ignoreBOM){if(s.length<3&&r&&s.every((l,c)=>l===[239,187,191][c]))return this.#e=s.slice(),"";s[0]===239&&s[1]===187&&s[2]===191&&(n=3)}s.length>0&&(this.#t=!0);let{text:o,rest:a}=this.#r(s,n,r);return a<s.length&&(this.#e=s.slice(a)),r||(this.#t=!1),o}#r(e,t,r){let s=[],n="",o=()=>{n+=String.fromCharCode.apply(null,s),s.length=0},a=()=>{if(this.fatal)throw new TypeError("The encoded data was not valid utf-8");s.push(65533)},l=t;for(;l<e.length;){s.length>8192&&o();let c=e[l]??0;if(c<128){s.push(c),l++;continue}let u,f,m=128,g=191;if(c>=194&&c<=223)u=1,f=c&31;else if(c>=224&&c<=239)u=2,f=c&15,c===224&&(m=160),c===237&&(g=159);else if(c>=240&&c<=244)u=3,f=c&7,c===240&&(m=144),c===244&&(g=143);else{a(),l++;continue}let p=l+1,_=!0;for(let k=0;k<u;k++,p++){if(p>=e.length){if(r)return o(),{text:n,rest:l};_=!1;break}let E=e[p]??0;if(E<m||E>g){_=!1;break}m=128,g=191,f=f<<6|E&63}if(!_){a(),l=p;continue}f>=65536?(f-=65536,s.push(55296+(f>>10),56320+(f&1023))):s.push(f),l=p}return o(),{text:n,rest:e.length}}};var K=globalThis;K.TextEncoder=H;K.TextDecoder=I;function Y(i){return{clock_time_get(o,a,l){let c=i(),u=new DataView(c.buffer);if(o===0||o===1){let f=BigInt(Date.now())*1000000n;return u.setBigUint64(l,f,!0),0}return 52},fd_write(o,a,l,c){let u=i(),f=new DataView(u.buffer),m=new Uint8Array(u.buffer),g=0;if(o!==1&&o!==2)return 8;for(let p=0;p<l;p++){let _=f.getUint32(a+p*8,!0),k=f.getUint32(a+p*8+4,!0),E=m.slice(_,_+k),y=new TextDecoder().decode(E);o===1?typeof process<"u"&&process.stdout?process.stdout.write(y):console.log(y):typeof process<"u"&&process.stderr?process.stderr.write(y):console.error(y),g+=k}return f.setUint32(c,g,!0),0},fd_close(o){return 52},fd_fdstat_get(o,a){let l=i(),c=new DataView(l.buffer);return o===1||o===2?(c.setUint8(a,2),c.setUint16(a+2,0,!0),c.setBigUint64(a+8,0n,!0),c.setBigUint64(a+16,0n,!0),0):8},fd_seek(o,a,l,c){return 52},random_get(o,a){let l=i(),c=new Uint8Array(l.buffer,o,a);if(typeof crypto<"u"&&crypto.getRandomValues)crypto.getRandomValues(c);else for(let u=0;u<a;u++)c[u]=Math.floor(Math.random()*256);return 0}}}var pe=new TextDecoder;function de(i,e){let t=new Uint8Array(i.buffer),r=e;for(;t[r]!==0;)r++;if(r===e)return{};let s=pe.decode(t.slice(e,r)),n={};for(let o of s.split(`
`)){let a=o.indexOf("=");a>0&&(n[o.slice(0,a)]=o.slice(a+1))}return n}function me(i,e){let t=`qjs_ext_${i.name.replace(/-/g,"_")}_versions`,r=i.instance.exports[t];if(typeof r!="function")return;let s=r();if(s!==0)return de(e,s)}function A(i,e){let t=0,r=0;for(;e.value<i.length;){let s=i[e.value++];if(t|=(s&127)<<r,(s&128)===0)break;r+=7}return t}function he(i){let e=WebAssembly.Module.customSections(i,"dylink.0");if(e.length===0)return null;let t=new Uint8Array(e[0]),r={value:0},s={memorySize:0,memoryAlignment:0,tableSize:0,tableAlignment:0,needed:[]};for(;r.value<t.length;){let n=A(t,r),o=A(t,r),a=r.value+o;if(n===1)s.memorySize=A(t,r),s.memoryAlignment=A(t,r),s.tableSize=A(t,r),s.tableAlignment=A(t,r);else if(n===2){let l=A(t,r);for(let c=0;c<l;c++){let u=A(t,r),f=new TextDecoder().decode(t.slice(r.value,r.value+u));r.value+=u,s.needed.push(f)}}r.value=a}return s}async function M(i,e,t,r,s,n){let o;i.wasm instanceof WebAssembly.Module?o=i.wasm:o=await WebAssembly.compile(i.wasm);let a=he(o);if(!a)throw new Error(`Extension "${i.name}" is not a WASM shared library (missing dylink.0 section)`);let l=e.memory,c=e.__indirect_function_table,u=e.__stack_pointer,f=e.malloc;if(!l)throw new Error("Main module does not export memory");if(!c)throw new Error("Main module does not export __indirect_function_table");if(!f)throw new Error("Main module does not export malloc");let m,g;if(n)m=n.memoryBase,g=n.tableBase;else if(a.memorySize>0){if(m=f(a.memorySize),m===0)throw new Error(`Failed to allocate ${a.memorySize} bytes for extension "${i.name}"`);new Uint8Array(l.buffer,m,a.memorySize).fill(0)}else m=0;n?(g=n.tableBase,g+a.tableSize>c.length&&c.grow(g+a.tableSize-c.length)):(g=c.length,a.tableSize>0&&c.grow(a.tableSize));let p=WebAssembly.Module.imports(o),_={env:{},"GOT.mem":{},"GOT.func":{}};if(p.some(d=>d.module==="wasi_snapshot_preview1")){let d=i.wasi&&s?i.wasi(s):void 0;_.wasi_snapshot_preview1={...t,...d,...r}}let E=new Set(WebAssembly.Module.exports(o).filter(d=>d.kind==="function").map(d=>d.name)),y=new Set;for(let d of p)if(d.module==="env"){if(d.name==="memory"&&d.kind==="memory")_.env.memory=l;else if(d.name==="__indirect_function_table"&&d.kind==="table")_.env.__indirect_function_table=c;else if(d.name==="__memory_base"&&d.kind==="global")_.env.__memory_base=new WebAssembly.Global({value:"i32",mutable:!1},m);else if(d.name==="__table_base"&&d.kind==="global")_.env.__table_base=new WebAssembly.Global({value:"i32",mutable:!1},g);else if(d.name==="__stack_pointer"&&d.kind==="global")_.env.__stack_pointer=u;else if(d.kind==="function"){let S=e[d.name];S&&typeof S=="function"?_.env[d.name]=S:(y.add(d.name),_.env[d.name]=()=>{throw new Error(`Extension "${i.name}" called unresolved symbol: env.${d.name}`)})}else if(d.kind==="global"){let S=e[d.name];S instanceof WebAssembly.Global?_.env[d.name]=S:_.env[d.name]=new WebAssembly.Global({value:"i32",mutable:!0},0)}}else if(d.module==="GOT.mem"&&d.kind==="global")_["GOT.mem"][d.name]=new WebAssembly.Global({value:"i32",mutable:!0},0);else if(d.module==="GOT.func"&&d.kind==="global"){let S=e[d.name];if(S&&typeof S=="function"){let D=c.length;c.grow(1),c.set(D,S),_["GOT.func"][d.name]=new WebAssembly.Global({value:"i32",mutable:!0},D)}else _["GOT.func"][d.name]=new WebAssembly.Global({value:"i32",mutable:!0},0)}let w=[...y].filter(d=>E.has(d)),x={};for(let d of w){let S={target:null};x[d]=S,_.env[d]=(...D)=>{if(!S.target)throw new Error(`Extension "${i.name}" called unresolved symbol during init: env.${d}`);return S.target(...D)}}let j=await WebAssembly.instantiate(o,_),b=j.exports;for(let d of w){let S=b[d];typeof S=="function"&&(x[d].target=S)}typeof b.__wasm_apply_data_relocs=="function"&&b.__wasm_apply_data_relocs(),typeof b.__wasm_call_ctors=="function"&&b.__wasm_call_ctors();let O=i.initFn??`qjs_ext_${i.name.replace(/-/g,"_")}_init`,P={name:i.name,module:o,instance:j,dylink:a,memoryBase:m,tableBase:g,initFn:O};return P.versions=me(P,l),P}function Q(i,e){let t=i.instance.exports[i.initFn];if(typeof t!="function")throw new Error(`Extension "${i.name}" does not export init function "${i.initFn}"`);let r=e.qjs_get_context_ptr(),s=e.qjs_get_runtime_ptr(),n=t(r,s);if(n!==0)throw new Error(`Extension "${i.name}" init function returned error code ${n}`)}async function Z(i,e,t,r,s,n){let o=[];for(let a of e){let l=i.find(u=>u.name===a.name);if(!l)throw new Error(`Extension "${a.name}" required by snapshot but not provided`);let c=await M(l,t,r,s,n,{memoryBase:a.memoryBase,tableBase:a.tableBase});c.initFn=a.initFn,o.push(c)}return o}var ee="3.6.2";var N=function(i,e,t){if(e!=null){if(typeof e!="object"&&typeof e!="function")throw new TypeError("Object expected.");var r,s;if(t){if(!Symbol.asyncDispose)throw new TypeError("Symbol.asyncDispose is not defined.");r=e[Symbol.asyncDispose]}if(r===void 0){if(!Symbol.dispose)throw new TypeError("Symbol.dispose is not defined.");r=e[Symbol.dispose],t&&(s=r)}if(typeof r!="function")throw new TypeError("Object not disposable.");s&&(r=function(){try{s.call(this)}catch(n){return Promise.reject(n)}}),i.stack.push({value:e,dispose:r,async:t})}else t&&i.stack.push({async:!0});return e},T=(function(i){return function(e){function t(o){e.error=e.hasError?new i(o,e.error,"An error was suppressed during disposal."):o,e.hasError=!0}var r,s=0;function n(){for(;r=e.stack.pop();)try{if(!r.async&&s===1)return s=0,e.stack.push(r),Promise.resolve().then(n);if(r.dispose){var o=r.dispose.call(r.value);if(r.async)return s|=2,Promise.resolve(o).then(n,function(a){return t(a),n()})}else s|=1}catch(a){t(a)}if(s===1)return e.hasError?Promise.reject(e.error):Promise.resolve();if(e.hasError)throw e.error}return n()}})(typeof SuppressedError=="function"?SuppressedError:function(i,e,t){var r=new Error(t);return r.name="SuppressedError",r.error=i,r.suppressed=e,r}),z=512*1024;var J={DATE:1,EVAL:2,REGEXP:4,JSON:8,PROXY:16,MAP_SET:32,TYPED_ARRAYS:64,PROMISE:128,BIG_INT:256,WEAK_REF:512,PERFORMANCE:1024,DOM_EXCEPTION:2048,ATOB_BTOA:4096,ALL:4294967295},F=1363825491,$=2,B=24,U=class i{exports;module;instance;encoder=new TextEncoder;decoder=new TextDecoder;disposed=!1;hostCallbacks=new Map;nextInternalId=1;interruptHandler=null;unhandledRejectionHandler=null;moduleNormalizeHandler=null;moduleLoadHandler=null;timezoneOffsetHandler=null;_global=null;_versions=null;_undefined=null;_null=null;_true=null;_false=null;_ownedHandles=new Set;_activeScope=null;loadedExtensions=[];constructor(e){this.module=e,this.instance=null,this.exports=null}setInstance(e){this.instance=e,this.exports=e.exports}get versions(){if(this.assertNotDisposed(),!this._versions){let e={"quickjs-wasi":ee,quickjs:this.readCString(this.exports.qjs_get_quickjs_version())};for(let t of this.loadedExtensions)t.versions&&Object.assign(e,t.versions);this._versions=e}return this._versions}get global(){return this._global||(this._global=new h(this,this.exports.qjs_get_global(),!0)),this._global}get undefined(){return this._undefined||(this._undefined=new h(this,this.exports.qjs_get_undefined(),!0)),this._undefined}get null(){return this._null||(this._null=new h(this,this.exports.qjs_get_null(),!0)),this._null}get true(){return this._true||(this._true=new h(this,this.exports.qjs_get_true(),!0)),this._true}get false(){return this._false||(this._false=new h(this,this.exports.qjs_get_false(),!0)),this._false}static async create(e){let t=i.normalizeOptions(e),r=await i.resolveModule(t.wasm),s=new i(r),{instance:n,wasiBuiltins:o,wasiUserOverrides:a,memoryProxy:l}=await i.instantiate(r,s,t.wasi);if(s.setInstance(n),s.exports._initialize(),(t.intrinsics!==void 0?s.exports.qjs_init2(t.intrinsics):s.exports.qjs_init())!==0)throw new Error("Failed to initialize QuickJS runtime");if(t.extensions){let u=n.exports;for(let f of t.extensions){let m=await M(f,u,o,a,l);s.loadedExtensions.push(m),Q(m,u)}}return i.applyLimits(s,t),s}static async restore(e,t){let r=i.normalizeOptions(t),s=await i.resolveModule(r.wasm),n=new i(s),{instance:o,wasiBuiltins:a,wasiUserOverrides:l,memoryProxy:c}=await i.instantiate(s,n,r.wasi);n.setInstance(o);let u=o.exports,f=n.exports.memory,m=f.buffer.byteLength/65536,g=Math.ceil(e.memory.byteLength/65536);if(g>m&&f.grow(g-m),e.extensions.length>0){let _=r.extensions??[];n.loadedExtensions=await Z(_,e.extensions,u,a,l,c)}return new Uint8Array(f.buffer).set(e.memory),n.exports.qjs_set_runtime_and_context(e.runtimePtr,e.contextPtr),n.exports.__stack_pointer.value=e.stackPointer,i.applyLimits(n,r),n}static serializeSnapshot(e){let t=new TextEncoder,r=4,s=[],n=[];for(let f of e.extensions){let m=t.encode(f.name),g=t.encode(f.initFn);s.push(m),n.push(g),r+=4+m.length+4+4+4+g.length}let o=B+r+e.memory.byteLength,a=new ArrayBuffer(o),l=new DataView(a),c=new Uint8Array(a);l.setUint32(0,F,!1),l.setUint8(4,$),l.setUint32(8,e.memory.byteLength,!0),l.setUint32(12,e.stackPointer,!0),l.setUint32(16,e.runtimePtr,!0),l.setUint32(20,e.contextPtr,!0);let u=B;l.setUint32(u,e.extensions.length,!0),u+=4;for(let f=0;f<e.extensions.length;f++){let m=e.extensions[f],g=s[f],p=n[f];l.setUint32(u,g.length,!0),u+=4,c.set(g,u),u+=g.length,l.setUint32(u,m.memoryBase,!0),u+=4,l.setUint32(u,m.tableBase,!0),u+=4,l.setUint32(u,p.length,!0),u+=4,c.set(p,u),u+=p.length}return c.set(e.memory,u),c}static deserializeSnapshot(e){if(e.length<B)throw new Error("Invalid snapshot: too small");let t=new DataView(e.buffer,e.byteOffset,e.byteLength),r=t.getUint32(0,!1);if(r!==F)throw new Error(`Invalid snapshot: bad magic (expected 0x${F.toString(16)}, got 0x${r.toString(16)})`);let s=t.getUint8(4);if(s!==$&&s!==1)throw new Error(`Unsupported snapshot version: ${s} (expected ${$})`);let n=t.getUint32(8,!0),o=t.getUint32(12,!0),a=t.getUint32(16,!0),l=t.getUint32(20,!0),c=[],u=B;if(s>=2){let g=t.getUint32(24,!0),p=28,_=new TextDecoder;for(let k=0;k<g;k++){let E=t.getUint32(p,!0);p+=4;let y=_.decode(e.slice(p,p+E));p+=E;let w=t.getUint32(p,!0);p+=4;let x=t.getUint32(p,!0);p+=4;let j=t.getUint32(p,!0);p+=4;let b=_.decode(e.slice(p,p+j));p+=j,c.push({name:y,memoryBase:w,tableBase:x,initFn:b})}u=p}let f=u+n;if(e.length<f)throw new Error(`Invalid snapshot: expected ${f} bytes, got ${e.length}`);return{memory:e.slice(u,u+n),stackPointer:o,runtimePtr:a,contextPtr:l,extensions:c}}static normalizeOptions(e){if(!e)return{wasm:void 0};if(e instanceof WebAssembly.Module)return{wasm:e};if(typeof e=="object"&&("wasm"in e||"wasi"in e||"memoryLimit"in e||"maxStackSize"in e||"interruptHandler"in e||"onUnhandledRejection"in e||"moduleLoader"in e||"intrinsics"in e||"extensions"in e||"timezoneOffset"in e)){let t=e;if(t.maxStackSize!==void 0&&(!Number.isInteger(t.maxStackSize)||t.maxStackSize<0||t.maxStackSize>z))throw new RangeError(`maxStackSize must be an integer between 0 and ${z}`);return t}return{wasm:e}}static applyLimits(e,t){t.memoryLimit!==void 0&&e.exports.qjs_set_memory_limit(t.memoryLimit),t.maxStackSize!==void 0&&e.exports.qjs_set_max_stack_size(t.maxStackSize),t.interruptHandler&&(e.interruptHandler=t.interruptHandler,e.exports.qjs_set_interrupt_handler(1)),t.onUnhandledRejection&&(e.unhandledRejectionHandler=t.onUnhandledRejection,e.exports.qjs_set_promise_rejection_handler(1)),t.moduleLoader&&(e.moduleLoadHandler=t.moduleLoader.load,e.moduleNormalizeHandler=t.moduleLoader.normalize??null,e.exports.qjs_set_module_loader(1));let r=t.timezoneOffset;if(typeof r=="function")e.timezoneOffsetHandler=s=>-r(s)*60;else if(typeof r=="number"){let s=-r*60;e.timezoneOffsetHandler=()=>s}else e.timezoneOffsetHandler=s=>-new Date(s*1e3).getTimezoneOffset()*60}static async resolveModule(e){if(e instanceof WebAssembly.Module)return e;if(e)return WebAssembly.compile(e);throw new TypeError("QuickJS: `wasm` option is required. Provide WASM bytes or a compiled `WebAssembly.Module`. The binary is shipped at `quickjs-wasi/quickjs.wasm` and can be loaded via your environment's preferred mechanism (e.g. `fetch()`, `node:fs/promises`, or a bundler import like Vite's `?url`).")}static async instantiate(e,t,r){let s=null,n=new Proxy({},{get(y,w){return s[w]}}),o=Y(()=>s),a=r?r(n):void 0,l={...o,...a},c=(y,w,x,j,b)=>t.handleHostCall(y,w,x,j,b),u=()=>t.interruptHandler&&t.interruptHandler()?1:0,f=(y,w,x)=>{if(!t.unhandledRejectionHandler){t.exports.qjs_free_value(y),t.exports.qjs_free_value(w);return}let j=new h(t,y),b=new h(t,w);try{t.unhandledRejectionHandler(j,b,x!==0)}finally{j.dispose(),b.dispose()}},m=y=>{let w=t.newError(y instanceof Error?y:String(y));t.exports.qjs_throw(w.ptr),w.dispose()},g=(y,w)=>{if(typeof y=="string")return y;let x=y!==null&&typeof y=="object"&&typeof y.then=="function"?"a Promise":`type ${typeof y}`;throw new TypeError(`moduleLoader.${w} must synchronously return a string (got ${x}). Async module loading is not supported. Pre-fetch module sources instead (see the "ES Modules" section of the quickjs-wasi README).`)},p=(y,w)=>{if(!t.moduleNormalizeHandler){let b=t.readCString(w);return t.writeString(b).ptr}let x=t.readCString(y),j=t.readCString(w);try{let b=g(t.moduleNormalizeHandler(x,j),"normalize");return t.writeString(b).ptr}catch(b){return m(b),0}},_=(y,w)=>{if(!t.moduleLoadHandler)return 0;let x=t.readCString(y);try{let j=g(t.moduleLoadHandler(x),"load"),{ptr:b,len:O}=t.writeString(j);return new Uint32Array(t.exports.memory.buffer,w,1)[0]=O,b}catch(j){return m(j),0}},k=(y,w)=>{let x=Number(BigInt(y)<<32n|BigInt(w>>>0));return t.timezoneOffsetHandler?t.timezoneOffsetHandler(x):0},E=await WebAssembly.instantiate(e,{env:{host_call:c,host_interrupt:u,host_promise_rejection:f,host_module_normalize:p,host_module_load:_,host_get_timezone_offset:k},wasi_snapshot_preview1:l});return s=E.exports.memory,{instance:E,wasiBuiltins:o,wasiUserOverrides:a,memoryProxy:n}}handleHostCall(e,t,r,s,n){let o=this.decoder.decode(new Uint8Array(this.exports.memory.buffer,e,t)),a=this.hostCallbacks.get(o);if(!a){let u=this.newError(`Host callback "${o}" is not registered: it was unregistered, its ephemeral function handle was disposed, or it was never re-registered after a snapshot restore.`);return this.exports.qjs_throw(u.ptr),u.dispose(),0}let l=new h(this,r,!1,!0),c=[];if(s>0&&n!==0){let u=new DataView(this.exports.memory.buffer);for(let f=0;f<s;f++){let m=u.getUint32(n+f*4,!0);c.push(new h(this,m,!1,!0))}}try{let u=a.call(l,...c);return this.exports.qjs_dup_value(u.ptr)}catch(u){let f=this.newError(u instanceof Error?u:String(u));return this.exports.qjs_throw(f.ptr),f.dispose(),0}}writeString(e){let t=we(e),r=this.exports.wasm_malloc(t.length+1);if(r===0)throw new Error("wasm_malloc failed");let s=new Uint8Array(this.exports.memory.buffer);return s.set(t,r),s[r+t.length]=0,{ptr:r,len:t.length}}readCString(e){let t=new Uint8Array(this.exports.memory.buffer),r=e;for(;t[r]!==0;)r++;return this.decoder.decode(t.slice(e,r))}throwIfException(e){if(this.exports.qjs_is_exception(e.ptr)!==0){let t=this.getException();throw e.dispose(),this._ownedHandles.add(t),new q(t)}return e}evalCode(e,t="<eval>",r=0){this.assertNotDisposed();let s=this.writeString(e),n=this.writeString(t),o=this.exports.qjs_eval(s.ptr,s.len,n.ptr,r);return this.exports.wasm_free(s.ptr),this.exports.wasm_free(n.ptr),this.throwIfException(new h(this,o))}compile(e,t="<compile>",r=0,s=0){this.assertNotDisposed();let n=this.writeString(e),o=this.writeString(t),a=this.exports.wasm_malloc(4),l=this.exports.qjs_compile(n.ptr,n.len,o.ptr,r,s,a);if(this.exports.wasm_free(n.ptr),this.exports.wasm_free(o.ptr),l===0){this.exports.wasm_free(a);let f=this.getException();throw new Error(`Compilation error: ${f.toString()}`)}let c=new Uint32Array(this.exports.memory.buffer,a,1)[0];this.exports.wasm_free(a);let u=new Uint8Array(this.exports.memory.buffer,l,c).slice();return this.exports.wasm_free(l),u}evalBytecode(e){this.assertNotDisposed();let t=this.exports.wasm_malloc(e.byteLength);new Uint8Array(this.exports.memory.buffer,t,e.byteLength).set(e);let r=this.exports.qjs_eval_bytecode(t,e.byteLength);return this.exports.wasm_free(t),this.throwIfException(new h(this,r))}executePendingJobs(){this.assertNotDisposed();let e=0;for(;this.exports.qjs_is_job_pending();){if(this.exports.qjs_execute_pending_job()<0){let r=this.getException();throw new Error(`Job execution error: ${r.toString()}`)}e++}return e}runGC(){this.assertNotDisposed(),this.exports.qjs_run_gc()}get gcThreshold(){return this.assertNotDisposed(),this.exports.qjs_get_gc_threshold()}set gcThreshold(e){this.assertNotDisposed(),this.exports.qjs_set_gc_threshold(e)}getMemoryUsage(){this.assertNotDisposed();let e=this.exports.wasm_malloc(208);this.exports.qjs_compute_memory_usage(e);let t=new BigInt64Array(this.exports.memory.buffer,e,26),r={mallocSize:Number(t[0]),mallocLimit:Number(t[1]),memoryUsedSize:Number(t[2]),mallocCount:Number(t[3]),memoryUsedCount:Number(t[4]),atomCount:Number(t[5]),atomSize:Number(t[6]),strCount:Number(t[7]),strSize:Number(t[8]),objCount:Number(t[9]),objSize:Number(t[10]),propCount:Number(t[11]),propSize:Number(t[12]),shapeCount:Number(t[13]),shapeSize:Number(t[14]),jsFuncCount:Number(t[15]),jsFuncSize:Number(t[16]),jsFuncCodeSize:Number(t[17]),jsFuncPc2lineCount:Number(t[18]),jsFuncPc2lineSize:Number(t[19]),cFuncCount:Number(t[20]),arrayCount:Number(t[21]),fastArrayCount:Number(t[22]),fastArrayElements:Number(t[23]),binaryObjectCount:Number(t[24]),binaryObjectSize:Number(t[25])};return this.exports.wasm_free(e),r}getGlobal(){return this.assertNotDisposed(),new h(this,this.exports.qjs_get_global())}newString(e){this.assertNotDisposed();let{ptr:t,len:r}=this.writeString(e),s=this.exports.qjs_new_string(t,r);return this.exports.wasm_free(t),new h(this,s)}newNumber(e){return this.assertNotDisposed(),new h(this,this.exports.qjs_new_number(e))}newBigInt(e){this.assertNotDisposed();let t=Number(e&0xffffffffn),r=Number(e>>32n&0xffffffffn);return new h(this,this.exports.qjs_new_big_int64(t,r))}newObject(){return this.assertNotDisposed(),new h(this,this.exports.qjs_new_object())}newArray(){return this.assertNotDisposed(),new h(this,this.exports.qjs_new_array())}newSymbolFor(e){this.assertNotDisposed();let{ptr:t,len:r}=this.writeString(e),s=new h(this,this.exports.qjs_new_symbol(t,r,1));return this.exports.wasm_free(t),s}newArrayBuffer(e){this.assertNotDisposed();let t=e instanceof ArrayBuffer?new Uint8Array(e):e,r=this.exports.wasm_malloc(t.length);if(r===0)throw new Error("wasm_malloc failed");new Uint8Array(this.exports.memory.buffer).set(t,r);let s=new h(this,this.exports.qjs_new_array_buffer(r,t.length));return this.exports.wasm_free(r),s}newUint8Array(e){this.assertNotDisposed();let t=this.exports.wasm_malloc(e.length);if(t===0)throw new Error("wasm_malloc failed");new Uint8Array(this.exports.memory.buffer).set(e,t);let r=new h(this,this.exports.qjs_new_uint8_array(t,e.length));return this.exports.wasm_free(t),r}getUndefined(){return this.assertNotDisposed(),new h(this,this.exports.qjs_get_undefined())}getNull(){return this.assertNotDisposed(),new h(this,this.exports.qjs_get_null())}getTrue(){return this.assertNotDisposed(),new h(this,this.exports.qjs_get_true())}getFalse(){return this.assertNotDisposed(),new h(this,this.exports.qjs_get_false())}newFunction(e,t){if(this.assertNotDisposed(),this.hostCallbacks.has(e))throw new Error(`Host callback with name "${e}" is already registered`);this.hostCallbacks.set(e,t);let{ptr:r,len:s}=this.writeString(e),n=this.exports.qjs_new_host_function(r,s,0);return this.exports.wasm_free(r),new h(this,n)}withScope(e){this.assertNotDisposed();let t=this._activeScope,r=new Set;this._activeScope=r;let s={escape:n=>(r.delete(n),t?.add(n),n)};try{return e(s)}finally{this._activeScope=t;for(let n of r)n.dispose()}}exportHandle(e){if(this.assertNotDisposed(),e.vm!==this)throw new Error("exportHandle: handle belongs to a different VM");if(e.disposed)throw new Error("exportHandle: handle is disposed");if(e._isBorrowed)throw new Error("exportHandle: cannot export a borrowed handle (host-callback this/argument); its box is freed when the callback returns. dup() it and export the duplicate.");return e.ptr}importHandle(e){if(this.assertNotDisposed(),!Number.isInteger(e)||e<=0||e>=this.exports.memory.buffer.byteLength)throw new Error(`importHandle: invalid token ${e}`);return new h(this,this.exports.qjs_dup_value(e))}newEphemeralFunction(e){this.assertNotDisposed();let t=`__ephemeral:${this.nextInternalId++}`;this.hostCallbacks.set(t,e);let{ptr:r,len:s}=this.writeString(t),n=this.exports.qjs_new_host_function(r,s,0);this.exports.wasm_free(r);let o=new h(this,n);return o._onDispose=()=>{this.hostCallbacks.delete(t)},o}unregisterHostCallback(e){return this.hostCallbacks.delete(e)}newInternalFunction(e,t){this.hostCallbacks.set(e,t);let{ptr:r,len:s}=this.writeString(e),n=this.exports.qjs_new_host_function(r,s,0);return this.exports.wasm_free(r),new h(this,n)}newPromise(){this.assertNotDisposed();let e=this.exports.wasm_malloc(4),t=this.exports.wasm_malloc(4),r=this.exports.qjs_new_promise(e,t),s=new DataView(this.exports.memory.buffer),n=s.getUint32(e,!0),o=s.getUint32(t,!0);this.exports.wasm_free(e),this.exports.wasm_free(t);let a=new h(this,r),l=new h(this,n),c=new h(this,o),u=this;u._ownedHandles.add(l),u._ownedHandles.add(c);let f=null;return{handle:a,get settled(){if(!f){let m;f=new Promise(_=>{m=_});let g=`__settle:${u.nextInternalId++}`,p=u.newInternalFunction(g,()=>(m(),u.hostCallbacks.delete(g),u.undefined));u.promiseThenRaw(a,p,p).dispose(),p.dispose()}return f},resolve(m){u.callFunctionRaw(l,u.undefined,m).dispose(),u._ownedHandles.delete(l),l.dispose()},reject(m){u.callFunctionRaw(c,u.undefined,m).dispose(),u._ownedHandles.delete(c),c.dispose()}}}resolvePromise(e){if(this.assertNotDisposed(),!this.exports.qjs_is_promise(e.ptr))return Promise.resolve({value:e.dup()});let t=this.exports.qjs_promise_state(e.ptr);return t===1?Promise.resolve({value:new h(this,this.exports.qjs_promise_result(e.ptr))}):t===2?Promise.resolve({error:new h(this,this.exports.qjs_promise_result(e.ptr))}):new Promise(r=>{let s=this.nextInternalId++,n=`__onFulfilled:${s}`,o=`__onRejected:${s}`,a=this.newInternalFunction(n,(...c)=>{let u=c[0]?.dup()??this.undefined;return this.hostCallbacks.delete(n),this.hostCallbacks.delete(o),r({value:u}),this.undefined}),l=this.newInternalFunction(o,(...c)=>{let u=c[0]?.dup()??this.undefined;return this.hostCallbacks.delete(n),this.hostCallbacks.delete(o),r({error:u}),this.undefined});this.promiseThenRaw(e,a,l).dispose(),a.dispose(),l.dispose()})}promiseThenRaw(e,t,r){return new h(this,this.exports.qjs_promise_then(e.ptr,t.ptr,r.ptr))}markPromiseHandled(e){this.assertNotDisposed(),this.exports.qjs_promise_mark_as_handled(e.ptr)}callFunction(e,t,...r){return this.throwIfException(this.callFunctionRaw(e,t,...r))}construct(e,...t){this.assertNotDisposed();let r=t.length,s=0;if(r>0){s=this.exports.wasm_malloc(r*4);let o=new DataView(this.exports.memory.buffer);for(let a=0;a<r;a++)o.setUint32(s+a*4,t[a].ptr,!0)}let n=this.exports.qjs_call_constructor(e.ptr,r,s);return s&&this.exports.wasm_free(s),this.throwIfException(new h(this,n))}callFunctionRaw(e,t,...r){this.assertNotDisposed();let s=r.length,n=0;if(s>0){n=this.exports.wasm_malloc(s*4);let a=new DataView(this.exports.memory.buffer);for(let l=0;l<s;l++)a.setUint32(n+l*4,r[l].ptr,!0)}let o=this.exports.qjs_call(e.ptr,t.ptr,s,n);return n&&this.exports.wasm_free(n),new h(this,o)}setProp(e,t,r){if(this.assertNotDisposed(),typeof t=="string"){let{ptr:s}=this.writeString(t);this.exports.qjs_set_prop_string(e.ptr,s,r.ptr),this.exports.wasm_free(s)}else this.exports.qjs_set_prop_value(e.ptr,t.ptr,r.ptr)}defineProp(e,t,r,s){this.assertNotDisposed();let n=0;if(s?.configurable&&(n|=1),s?.writable&&(n|=2),s?.enumerable&&(n|=4),typeof t=="string"){let{ptr:o}=this.writeString(t);this.exports.qjs_define_prop_string(e.ptr,o,r.ptr,n),this.exports.wasm_free(o)}else this.exports.qjs_define_prop_value(e.ptr,t.ptr,r.ptr,n)}getProp(e,t){return this.assertNotDisposed(),new h(this,this.exports.qjs_get_prop_value(e.ptr,t.ptr))}getException(){return this.assertNotDisposed(),new h(this,this.exports.qjs_get_exception())}newError(e){this.assertNotDisposed();let t=this.exports.qjs_new_error(),r=new h(this,t);if(typeof e=="string"){let s=this.newString(e);r.setProp("message",s),s.dispose()}else{let s=this.newString(e.message);if(r.setProp("message",s),s.dispose(),e.name){let n=this.newString(e.name);r.setProp("name",n),n.dispose()}if(e.stack){let n=this.newString(e.stack);r.setProp("stack",n),n.dispose()}}return r}typeof(e){this.assertNotDisposed();let t=this.exports;return t.qjs_is_undefined(e.ptr)?"undefined":t.qjs_is_null(e.ptr)?"object":t.qjs_is_bool(e.ptr)?"boolean":t.qjs_is_number(e.ptr)?"number":t.qjs_is_big_int(e.ptr)?"bigint":t.qjs_is_string(e.ptr)?"string":t.qjs_is_symbol(e.ptr)?"symbol":t.qjs_is_function(e.ptr)?"function":t.qjs_is_object(e.ptr)?"object":"unknown"}dump(e){return this.assertNotDisposed(),this._dump(e,new Map)}_dump(e,t){let r=this.exports;if(!r.qjs_is_undefined(e.ptr)){if(r.qjs_is_null(e.ptr))return null;if(r.qjs_is_bool(e.ptr))return r.qjs_get_bool(e.ptr)!==0;if(r.qjs_is_number(e.ptr))return r.qjs_get_float64(e.ptr);if(r.qjs_is_string(e.ptr))return e.toString();if(r.qjs_is_big_int(e.ptr))return e.toBigInt();if(r.qjs_is_symbol(e.ptr)){let s=r.wasm_malloc(4),n=r.qjs_get_symbol_description(e.ptr,s),a=new DataView(r.memory.buffer).getUint32(s,!0);if(r.wasm_free(s),n===1){let l=new h(this,a),c=l.toString();return l.dispose(),Symbol.for(c)}else if(n===2){new h(this,a).dispose();return}return}if(r.qjs_is_array_buffer(e.ptr))return e.toArrayBuffer();if(r.qjs_is_exception(e.ptr)){let s=this.getException(),n=s.toString();return s.dispose(),new Error(n)}if(!r.qjs_is_function(e.ptr)){if(r.qjs_is_object(e.ptr)){let s=r.qjs_get_value_ptr(e.ptr);if(s){let n=t.get(s);if(n!==void 0)return n}}if(r.qjs_is_object(e.ptr)){let s=r.wasm_malloc(4),n=r.wasm_malloc(4),o=r.wasm_malloc(4),a=r.qjs_get_typed_array_buffer(e.ptr,s,n,o),l=new h(this,a);if(r.qjs_is_exception(l.ptr)===0){let c=new DataView(r.memory.buffer),u=c.getUint32(s,!0),f=c.getUint32(n,!0),m=c.getUint32(o,!0);r.wasm_free(s),r.wasm_free(n),r.wasm_free(o);let g=r.wasm_malloc(4),p=r.qjs_get_array_buffer(l.ptr,g);if(r.wasm_free(g),l.dispose(),p!==0){let _=new Uint8Array(r.memory.buffer,p+u,f).slice();switch(m){case 1:return _;case 2:return new Uint16Array(_.buffer);case 4:return new Uint32Array(_.buffer);case 8:return new Float64Array(_.buffer);default:return _}}}else l.dispose(),r.wasm_free(s),r.wasm_free(n),r.wasm_free(o)}if(r.qjs_is_array(e.ptr)){let s=e.getProp("length"),n=r.qjs_get_float64(s.ptr);s.dispose();let o=[],a=r.qjs_get_value_ptr(e.ptr);a&&t.set(a,o);for(let l=0;l<n;l++){let c=r.qjs_get_prop_uint32(e.ptr,l),u=new h(this,c);o.push(this._dump(u,t)),u.dispose()}return o}if(r.qjs_is_error(e.ptr)){let s=e.getProp("name"),n=e.getProp("message"),o=e.getProp("stack"),a=s.isUndefined?"Error":s.toString(),l=n.isUndefined?"":n.toString(),c=o.isUndefined?void 0:o.toString();s.dispose(),n.dispose(),o.dispose();let u=new Error(l);return u.name=a,c!==void 0&&(u.stack=c),u}if(r.qjs_is_object(e.ptr)){let s=r.qjs_get_own_property_names(e.ptr),n=new h(this,s);if(r.qjs_is_exception(n.ptr)!==0)return n.dispose(),{};let o=n.getProp("length"),a=r.qjs_get_float64(o.ptr);o.dispose();let l={},c=r.qjs_get_value_ptr(e.ptr);c&&t.set(c,l);for(let u=0;u<a;u++){let f=r.qjs_get_prop_uint32(n.ptr,u),m=new h(this,f),g=m.toString();m.dispose();let p=e.getProp(g);l[g]=this._dump(p,t),p.dispose()}return n.dispose(),l}}}}hostToHandle(e){if(this.assertNotDisposed(),e===void 0)return this.undefined;if(e===null)return this.null;if(e===!0)return this.true;if(e===!1)return this.false;if(typeof e=="number")return this.newNumber(e);if(typeof e=="string")return this.newString(e);if(typeof e=="bigint")return this.newBigInt(e);if(typeof e=="symbol"){let t=Symbol.keyFor(e);if(t!==void 0)return this.newSymbolFor(t);throw new Error("Cannot convert local symbol to QuickJS handle. Use Symbol.for() for cross-boundary symbols.")}if(e instanceof Promise){let t=this.newPromise();return e.then(r=>{t.resolve(this.hostToHandle(r)),this.executePendingJobs()},r=>{t.reject(this.hostToHandle(r)),this.executePendingJobs()}),t.handle}if(e instanceof Error)return this.newError(e);if(e instanceof ArrayBuffer)return this.newArrayBuffer(e);if(e instanceof Uint8Array)return this.newUint8Array(e);if(ArrayBuffer.isView(e))return this.newArrayBuffer(new Uint8Array(e.buffer,e.byteOffset,e.byteLength));if(Array.isArray(e)){let t=this.newArray();for(let r=0;r<e.length;r++){let s=this.hostToHandle(e[r]);this.exports.qjs_set_prop_uint32(t.ptr,r,s.ptr),s.dispose()}return t}if(typeof e=="object"&&e!==null){let t=this.newObject();for(let[r,s]of Object.entries(e)){let n=this.hostToHandle(s);t.setProp(r,n),n.dispose()}return t}return this.undefined}snapshot(){return this.assertNotDisposed(),{memory:new Uint8Array(this.exports.memory.buffer).slice(),stackPointer:this.exports.__stack_pointer.value,runtimePtr:this.exports.qjs_get_runtime_ptr(),contextPtr:this.exports.qjs_get_context_ptr(),extensions:this.loadedExtensions.map(e=>({name:e.name,memoryBase:e.memoryBase,tableBase:e.tableBase,initFn:e.initFn}))}}registerHostCallback(e,t){this.hostCallbacks.set(e,t)}dispose(){this.disposed||(this.disposed=!0,this._global=null,this._undefined=null,this._null=null,this._true=null,this._false=null,this._ownedHandles.clear(),this.hostCallbacks.clear(),this._activeScope=null,this.exports=null,this.instance=null,this.module=null)}[Symbol.dispose](){this.dispose()}assertNotDisposed(){if(this.disposed)throw new Error("QuickJS instance has been disposed")}_getExports(){return this.exports}_getMemory(){return this.exports.memory}_writeString(e){return this.writeString(e)}_readCString(e){return this.readCString(e)}};function C(i){return i.includes("\0")||te.test(i)}var ge=new TextDecoder,_e=new TextEncoder,te=/(?:[\uD800-\uDBFF](?![\uDC00-\uDFFF]))|(?:(?<![\uD800-\uDBFF])[\uDC00-\uDFFF])/;function we(i){if(!te.test(i))return _e.encode(i);let e=[];for(let t=0;t<i.length;t++){let r=i.charCodeAt(t);if(r<128)e.push(r);else if(r<2048)e.push(192|r>>6,128|r&63);else if(r>=55296&&r<=56319&&t+1<i.length){let s=i.charCodeAt(t+1);if(s>=56320&&s<=57343){let n=65536+(r-55296<<10)+(s-56320);e.push(240|n>>18,128|n>>12&63,128|n>>6&63,128|n&63),t++;continue}e.push(224|r>>12,128|r>>6&63,128|r&63)}else e.push(224|r>>12,128|r>>6&63,128|r&63)}return new Uint8Array(e)}function ye(i){let e=!1;for(let s=0;s<i.length-1;s++)if(i[s]===237&&i[s+1]>=160&&i[s+1]<=191){e=!0;break}if(!e)return ge.decode(i);let t="",r=0;for(;r<i.length;){let s=i[r];if(s<128)t+=String.fromCharCode(s),r+=1;else if(s<224)t+=String.fromCharCode((s&31)<<6|i[r+1]&63),r+=2;else if(s<240)t+=String.fromCharCode((s&15)<<12|(i[r+1]&63)<<6|i[r+2]&63),r+=3;else{let n=(s&7)<<18|(i[r+1]&63)<<12|(i[r+2]&63)<<6|i[r+3]&63;t+=String.fromCodePoint(n),r+=4}}return t}var q=class extends Error{handle;#e;#t;#r;constructor(e){let t={stack:[],error:void 0,hasError:!1};try{super(),this.handle=e,delete this.stack;let r=N(t,e.getProp("message"),!1);this.#e=e.getProp("name").consume(s=>s.isUndefined?"Error":s.toString()),this.#t=r.isUndefined?e.toString():r.toString(),this.#r=e.getProp("stack").consume(s=>s.isUndefined?void 0:s.toString())}catch(r){t.error=r,t.hasError=!0}finally{T(t)}}get name(){return this.#e}set name(e){this.#e=e}get message(){return this.#t}set message(e){this.#t=e}get stack(){return this.#r}set stack(e){this.#r=e}dispose(){this.handle.dispose()}[Symbol.dispose](){this.handle.dispose()}},h=class i{vm;ptr;disposed_=!1;singleton;borrowed;_onDispose;constructor(e,t,r=!1,s=!1){this.vm=e,this.ptr=t,this.singleton=r,this.borrowed=s,!r&&!s&&e._activeScope?.add(this)}get _isBorrowed(){return this.borrowed}get disposed(){return this.disposed_}get isUndefined(){return this.vm._getExports().qjs_is_undefined(this.ptr)!==0}get isNull(){return this.vm._getExports().qjs_is_null(this.ptr)!==0}get isBool(){return this.vm._getExports().qjs_is_bool(this.ptr)!==0}get isNumber(){return this.vm._getExports().qjs_is_number(this.ptr)!==0}get isString(){return this.vm._getExports().qjs_is_string(this.ptr)!==0}get isSymbol(){return this.vm._getExports().qjs_is_symbol(this.ptr)!==0}get isBigInt(){return this.vm._getExports().qjs_is_big_int(this.ptr)!==0}get isObject(){return this.vm._getExports().qjs_is_object(this.ptr)!==0}get isArray(){return this.vm._getExports().qjs_is_array(this.ptr)!==0}get isFunction(){return this.vm._getExports().qjs_is_function(this.ptr)!==0}get isError(){return this.vm._getExports().qjs_is_error(this.ptr)!==0}get isPromise(){return this.vm._getExports().qjs_is_promise(this.ptr)!==0}get isArrayBuffer(){return this.vm._getExports().qjs_is_array_buffer(this.ptr)!==0}get isProxy(){return this.vm._getExports().qjs_is_proxy(this.ptr)!==0}get isMap(){return this.vm._getExports().qjs_is_map(this.ptr)!==0}get isSet(){return this.vm._getExports().qjs_is_set(this.ptr)!==0}get isDate(){return this.vm._getExports().qjs_is_date(this.ptr)!==0}get isRegExp(){return this.vm._getExports().qjs_is_regexp(this.ptr)!==0}get isWeakRef(){return this.vm._getExports().qjs_is_weak_ref(this.ptr)!==0}get isWeakMap(){return this.vm._getExports().qjs_is_weak_map(this.ptr)!==0}get isWeakSet(){return this.vm._getExports().qjs_is_weak_set(this.ptr)!==0}get isDataView(){return this.vm._getExports().qjs_is_data_view(this.ptr)!==0}get identity(){return this.vm._getExports().qjs_get_value_ptr(this.ptr)}toBoolean(){return this.vm._getExports().qjs_get_bool(this.ptr)!==0}get classId(){return this.vm._getExports().qjs_get_class_id(this.ptr)}get className(){let e=new i(this.vm,this.vm._getExports().qjs_get_class_name(this.ptr));if(this.vm._getExports().qjs_is_exception(e.ptr)!==0)throw e.dispose(),new q(this.vm.getException());try{return e.isUndefined?void 0:e.toString()}finally{e.dispose()}}get promiseState(){return this.vm._getExports().qjs_promise_state(this.ptr)}get typeof(){return this.vm.typeof(this)}get length(){let e=this.getProp("length"),t=e.toNumber();return e.dispose(),t}get constructorName(){let e=this.getProp("constructor");if(e.isUndefined||e.isNull){e.dispose();return}let t=e.getProp("name");if(e.dispose(),t.isUndefined||t.isNull){t.dispose();return}let r=t.toString();return t.dispose(),r}keys(){let e=this.vm._getExports(),t=e.qjs_get_own_property_names(this.ptr),r=new i(this.vm,t);if(e.qjs_is_exception(r.ptr)!==0)return r.dispose(),[];let s=r.getProp("length"),n=e.qjs_get_float64(s.ptr);s.dispose();let o=[];for(let a=0;a<n;a++){let l=e.qjs_get_prop_uint32(r.ptr,a),c=new i(this.vm,l);o.push(c.toString()),c.dispose()}return r.dispose(),o}getOwnPropertyNames(){let e=this.vm._getExports(),t=e.qjs_get_own_property_names_all(this.ptr),r=new i(this.vm,t);if(e.qjs_is_exception(r.ptr)!==0)return r.dispose(),[];let s=r.getProp("length"),n=e.qjs_get_float64(s.ptr);s.dispose();let o=[];for(let a=0;a<n;a++){let l=e.qjs_get_prop_uint32(r.ptr,a),c=new i(this.vm,l);o.push(c.toString()),c.dispose()}return r.dispose(),o}getOwnPropertyKeys(){let e=this.vm._getExports(),t=e.qjs_get_own_property_keys(this.ptr),r=new i(this.vm,t);if(e.qjs_is_exception(r.ptr)!==0)return r.dispose(),[];let s=r.getProp("length"),n=e.qjs_get_float64(s.ptr);s.dispose();let o=[];for(let a=0;a<n;a++){let l=e.qjs_get_prop_uint32(r.ptr,a),c=new i(this.vm,l);c.isSymbol?o.push(c):(o.push(c.toString()),c.dispose())}return r.dispose(),o}getOwnPropertyDescriptor(e){let t={stack:[],error:void 0,hasError:!1};try{let r=this.vm._getExports(),s,n;typeof e=="string"?(s=this.vm.newString(e),n=s.ptr):n=e.ptr;let o=r.qjs_get_own_property_descriptor(this.ptr,n);if(s?.dispose(),o===0)return;let a=N(t,new i(this.vm,o),!1);if(r.qjs_is_exception(a.ptr)!==0)throw new q(this.vm.getException());let l=a.getProp("enumerable").consume(u=>r.qjs_get_bool(u.ptr)!==0),c=a.getProp("configurable").consume(u=>r.qjs_get_bool(u.ptr)!==0);return a.hasOwnProperty("value")?{value:a.getProp("value"),writable:a.getProp("writable").consume(u=>r.qjs_get_bool(u.ptr)!==0),enumerable:l,configurable:c}:{get:a.getProp("get"),set:a.getProp("set"),enumerable:l,configurable:c}}catch(r){t.error=r,t.hasError=!0}finally{T(t)}}hasOwnProperty(e){if(C(e)){let s={stack:[],error:void 0,hasError:!1};try{let n=N(s,this.vm.newString(e),!1);return this.vm._getExports().qjs_has_own_property_value(this.ptr,n.ptr)===1}catch(n){s.error=n,s.hasError=!0}finally{T(s)}}let{ptr:t}=this.vm._writeString(e),r=this.vm._getExports().qjs_has_own_property(this.ptr,t);return this.vm._getExports().wasm_free(t),r===1}propertyIsEnumerable(e){if(C(e)){let s={stack:[],error:void 0,hasError:!1};try{let n=N(s,this.vm.newString(e),!1);return this.vm._getExports().qjs_property_is_enumerable_value(this.ptr,n.ptr)===1}catch(n){s.error=n,s.hasError=!0}finally{T(s)}}let{ptr:t}=this.vm._writeString(e),r=this.vm._getExports().qjs_property_is_enumerable(this.ptr,t);return this.vm._getExports().wasm_free(t),r===1}getPrototypeOf(){let e=this.vm._getExports().qjs_get_prototype_of(this.ptr);return new i(this.vm,e)}getProxyTarget(){let e=this.vm._getExports().qjs_get_proxy_target(this.ptr),t=new i(this.vm,e);if(this.vm._getExports().qjs_is_exception(t.ptr)!==0)throw t.dispose(),new q(this.vm.getException());return t}getProxyHandler(){let e=this.vm._getExports().qjs_get_proxy_handler(this.ptr),t=new i(this.vm,e);if(this.vm._getExports().qjs_is_exception(t.ptr)!==0)throw t.dispose(),new q(this.vm.getException());return t}getProp(e){if(C(e)){let s={stack:[],error:void 0,hasError:!1};try{let n=N(s,this.vm.newString(e),!1);return this.vm.getProp(this,n)}catch(n){s.error=n,s.hasError=!0}finally{T(s)}}let{ptr:t}=this.vm._writeString(e),r=this.vm._getExports().qjs_get_prop_string(this.ptr,t);return this.vm._getExports().wasm_free(t),new i(this.vm,r)}setProp(e,t){if(C(e)){let s={stack:[],error:void 0,hasError:!1};try{let n=N(s,this.vm.newString(e),!1);this.vm.setProp(this,n,t);return}catch(n){s.error=n,s.hasError=!0}finally{T(s)}}let{ptr:r}=this.vm._writeString(e);this.vm._getExports().qjs_set_prop_string(this.ptr,r,t.ptr),this.vm._getExports().wasm_free(r)}defineProp(e,t,r){let s=0;if(r?.configurable&&(s|=1),r?.writable&&(s|=2),r?.enumerable&&(s|=4),typeof e=="string"){if(C(e)){let o={stack:[],error:void 0,hasError:!1};try{let a=N(o,this.vm.newString(e),!1);this.vm._getExports().qjs_define_prop_value(this.ptr,a.ptr,t.ptr,s);return}catch(a){o.error=a,o.hasError=!0}finally{T(o)}}let{ptr:n}=this.vm._writeString(e);this.vm._getExports().qjs_define_prop_string(this.ptr,n,t.ptr,s),this.vm._getExports().wasm_free(n)}else this.vm._getExports().qjs_define_prop_value(this.ptr,e.ptr,t.ptr,s)}toNumber(){return this.vm._getExports().qjs_get_float64(this.ptr)}toBigInt(){let e=this.vm._getExports(),t=e.wasm_malloc(4),r=e.wasm_malloc(4);if(e.qjs_get_big_int64(this.ptr,t,r)!==0)throw e.wasm_free(t),e.wasm_free(r),new Error("Failed to convert value to BigInt");let n=new DataView(e.memory.buffer),o=n.getUint32(t,!0),a=n.getInt32(r,!0);return e.wasm_free(t),e.wasm_free(r),BigInt(a)<<32n|BigInt(o)}toArrayBuffer(){let e=this.vm._getExports(),t=e.wasm_malloc(4);if(e.qjs_is_array_buffer(this.ptr)){let g=e.qjs_get_array_buffer(this.ptr,t);if(g===0)throw e.wasm_free(t),new Error("Failed to get ArrayBuffer data");let _=new DataView(e.memory.buffer).getUint32(t,!0);return e.wasm_free(t),new Uint8Array(e.memory.buffer,g,_).slice().buffer}e.wasm_free(t);let r=e.wasm_malloc(4),s=e.wasm_malloc(4),n=e.wasm_malloc(4),o=e.qjs_get_typed_array_buffer(this.ptr,r,s,n),a=new i(this.vm,o);if(this.vm._getExports().qjs_is_exception(a.ptr)!==0)throw a.dispose(),e.wasm_free(r),e.wasm_free(s),e.wasm_free(n),new Error("Value is not an ArrayBuffer or typed array");let l=new DataView(e.memory.buffer),c=l.getUint32(r,!0),u=l.getUint32(s,!0);e.wasm_free(r),e.wasm_free(s),e.wasm_free(n);let f=e.wasm_malloc(4),m=e.qjs_get_array_buffer(a.ptr,f);if(e.wasm_free(f),a.dispose(),m===0)throw new Error("Failed to get ArrayBuffer data from typed array");return new Uint8Array(e.memory.buffer,m+c,u).slice().buffer}toUint8Array(){return new Uint8Array(this.toArrayBuffer())}toString(){let e=this.vm._getExports(),t=e.wasm_malloc(4);if(t===0)throw new Error("wasm_malloc failed");try{let r=e.qjs_get_string_len(this.ptr,t);if(r===0)return"<null>";let s=new DataView(e.memory.buffer).getUint32(t,!0),n=new Uint8Array(e.memory.buffer,r,s),o=ye(n);return e.qjs_free_cstring(r),o}finally{e.wasm_free(t)}}consume(e){try{return e(this)}finally{this.dispose()}}dup(){return new i(this.vm,this.vm._getExports().qjs_dup_value(this.ptr))}dispose(){if(!(this.singleton||this.borrowed)&&!this.disposed_){this.disposed_=!0,this._onDispose?.(),this._onDispose=void 0;let e=this.vm._getExports();e&&e.qjs_free_value(this.ptr)}}[Symbol.dispose](){this.dispose()}};var L='image expects a non-empty image URL string, an object with image_url, or an image block { type: "image", data, mimeType }',W=`(function (bridge, toolsJson, globalsJson, storeJson, pendingJson) {
	"use strict";

	// Freeze every object reachable from the built-in globals, plus the intrinsics that are only
	// reachable from instances (iterator and generator prototypes, %TypedArray%).
	//
	// Freezing alone breaks ordinary code through the "override mistake": a data property that is
	// read-only on a prototype cannot be assigned on an instance either, so
	// this.name = "MyError" in an Error subclass would throw. Commonly overridden properties
	// become accessors whose setter defines an own property on the instance instead.
	(function lockdown() {
		const OVERRIDABLE = new Set(["constructor", "name", "message", "toString", "toLocaleString", "valueOf", "toJSON"]);
		const seen = new Set([globalThis]);
		const queue = [];
		const add = (value) => {
			if ((typeof value === "object" && value !== null) || typeof value === "function") {
				if (!seen.has(value)) {
					seen.add(value);
					queue.push(value);
				}
			}
		};

		// Accessors from an object literal have no own prototype object, unlike function expressions,
		// whose prototype.constructor would be converted again without end.
		function allowOverride(object, key, value, enumerable) {
			const { get, set } = Object.getOwnPropertyDescriptor(
				{
					get accessor() {
						return value;
					},
					set accessor(next) {
						if (this === object) {
							throw new TypeError("Cannot assign to read only property '" + String(key) + "' of a built-in");
						}
						if ((typeof this !== "object" || this === null) && typeof this !== "function") return;
						Object.defineProperty(this, key, { value: next, writable: true, enumerable: true, configurable: true });
					},
				},
				"accessor",
			);
			Object.defineProperty(object, key, { get, set, enumerable, configurable: false });
			add(get);
			add(set);
		}

		for (const key of Reflect.ownKeys(globalThis)) {
			const descriptor = Object.getOwnPropertyDescriptor(globalThis, key);
			add(descriptor.value);
			add(descriptor.get);
			add(descriptor.set);
			if ("value" in descriptor && descriptor.configurable) {
				Object.defineProperty(globalThis, key, { writable: false, configurable: false });
			}
		}
		add(Object.getPrototypeOf(function* () {}));
		add(Object.getPrototypeOf(async function () {}));
		add(Object.getPrototypeOf(async function* () {}));
		add(Object.getPrototypeOf(Int8Array));
		add(Object.getPrototypeOf([][Symbol.iterator]()));
		add(Object.getPrototypeOf(new Map()[Symbol.iterator]()));
		add(Object.getPrototypeOf(new Set()[Symbol.iterator]()));
		add(Object.getPrototypeOf(""[Symbol.iterator]()));
		add(Object.getPrototypeOf(/a/[Symbol.matchAll]("")));
		if (typeof Iterator === "function") {
			if (typeof Iterator.prototype.map === "function") add(Object.getPrototypeOf([].values().map((x) => x)));
			if (typeof Iterator.from === "function") add(Object.getPrototypeOf(Iterator.from({ next() {} })));
		}

		while (queue.length > 0) {
			const object = queue.pop();
			add(Object.getPrototypeOf(object));
			const descriptors = Object.getOwnPropertyDescriptors(object);
			for (const key of Reflect.ownKeys(descriptors)) {
				const descriptor = descriptors[key];
				if ("value" in descriptor) {
					add(descriptor.value);
					if (
						descriptor.writable &&
						descriptor.configurable &&
						(object === Object.prototype || OVERRIDABLE.has(key))
					) {
						allowOverride(object, key, descriptor.value, descriptor.enumerable);
					}
				} else {
					add(descriptor.get);
					add(descriptor.set);
				}
			}
			Object.freeze(object);
		}
	})();
	const stringify = JSON.stringify;
	const parse = JSON.parse;
	const promiseThen = Promise.prototype.then;
	const ErrorCtor = Error;
	const TypeErrorCtor = TypeError;
	const RangeErrorCtor = RangeError;
	const pending = new Map();
	let nextId = 1;
	let finished = false;
	// Thrown by exit() to unwind the script after it already reported success.
	const EXIT = Object.freeze({});

	function done(ok, payload, writes) {
		if (finished) return;
		finished = true;
		bridge("done", ok, payload, writes);
	}

	function serialize(value) {
		return value === undefined ? undefined : stringify(value);
	}

	// QuickJS stacks list frames only. Prefix "Name: message" like V8 so the
	// text reads the same as a Node error, and drop this prelude's frames.
	// A script that declares a global's name (const api = await api(...)) hides the global from its first line, and
	// QuickJS only says "api is not initialized".
	function messageOf(error) {
		const message = String(error.message);
		const name = error.name === "ReferenceError" ? /^(\\S+) is not initialized$/.exec(message)?.[1] : undefined;
		return name !== undefined && name in globalThis
			? message + ": the script declares its own " + name + ", which hides the global " + name + "; name the variable differently"
			: message;
	}

	function errorText(error) {
		const head = error.message ? error.name + ": " + messageOf(error) : String(error.name);
		const frames =
			typeof error.stack === "string"
				? error.stack.split("\\n").filter((line) => line.trim() && !line.includes("codemode-prelude.js"))
				: [];
		return [head, ...frames].join("\\n");
	}

	function format(value) {
		if (typeof value === "string") return value;
		if (value instanceof ErrorCtor) return errorText(value);
		// JSON.stringify turns NaN and Infinity into "null".
		if (typeof value === "number") return String(value);
		try {
			const json = stringify(value);
			return json === undefined ? String(value) : json;
		} catch {
			return String(value);
		}
	}

	// The host requires string fields. A script can set an error's name or message to anything, so
	// they are coerced, and a value whose coercion throws gets a placeholder.
	function describeError(error) {
		try {
			if (error instanceof ErrorCtor) {
				return stringify({ name: String(error.name), message: messageOf(error), stack: errorText(error) });
			}
			return stringify({ message: String(format(error)) });
		} catch {
			return stringify({ message: "The script threw a value that cannot be described" });
		}
	}

	function caller(kind, name, spread) {
		return (...args) =>
			new Promise((resolve, reject) => {
				let json;
				try {
					json = serialize(spread ? args : args[0]);
				} catch (error) {
					reject(error);
					return;
				}
				const id = nextId++;
				pending.set(id, { resolve, reject });
				bridge(kind, id, name, json);
			});
	}

	const tools = Object.create(null);
	const allTools = [];
	for (const { name, jsName, description } of parse(toolsJson)) {
		const fn = caller("call", name);
		// The first tool wins when two names normalize to the same identifier.
		if (!(jsName in tools)) {
			tools[jsName] = fn;
			allTools.push(Object.freeze({ name: jsName, description }));
		}
		if (!(name in tools)) tools[name] = fn;
	}
	Object.freeze(tools);
	Object.freeze(allTools);

	// A member spelled like exactly one member but for case and punctuation is that member: models trained on other
	// harnesses write tools.Bash for tools.bash. Only then the fallback (a namespace below) is asked. Reading any other
	// member that does not exist throws an error that names the close matches, instead of a later "not a function".
	// \`in\` checks still work. \`comparable\` is pi-codemode's \`comparableName\`.
	const comparable = (name) => name.toLowerCase().replace(/[^a-z0-9]/g, "");
	function guard(target, label, names, hint, fallback, apply) {
		return new Proxy(target, {
			apply,
			get(object, property, receiver) {
				if (typeof property !== "string" || property in object || property in Object.prototype || property === "then" || property === "toJSON") {
					return Reflect.get(object, property, receiver);
				}
				const wanted = comparable(property);
				const exact = names.filter((name) => comparable(name) === wanted);
				if (exact.length === 1) return Reflect.get(object, exact[0], receiver);
				const found = fallback?.(property);
				if (found !== undefined) return found;
				const close = exact.length > 0 ? exact : names.filter((name) => wanted && (comparable(name).includes(wanted) || wanted.includes(comparable(name))));
				let message = label + "." + property + " does not exist.";
				if (close.length > 0) message += " Did you mean " + close.slice(0, 5).map((name) => label + "." + name).join(", ") + "?";
				else if (names.length <= 20) message += " Available: " + names.join(", ") + ".";
				if (hint) message += " " + hint(property);
				message += ' Check for a member with "' + property + '" in ' + label + ".";
				throw new TypeErrorCtor(message);
			},
		});
	}
	// A host with \`api()\` (pi-codemode's discovery) is pointed at it; it answers a namespace or a search alike.
	const hasApi = parse(globalsJson).some((global) => global.name === "api");
	const toolNames = allTools.map((tool) => tool.name);
	const toolsHint = (prefix) => (property) =>
		hasApi ? 'await api("' + prefix + property + '") shows the APIs it may mean.' : "ALL_TOOLS lists every tool.";

	// Models often write a namespace as a member: tools.a__b.c (or tools.a.b.c) calls tools.a__b__c. A namespace is a
	// frozen function holding the tools below it, never listed in tools; calling it, as models also do, says what to call.
	// Names compare by their \`__\`-separated segments, each but for case and punctuation: \`tools.MCP.Docs.search\` is
	// \`mcp__docs__search\`.
	const segmentsOf = (name) => name.split("__").map(comparable);
	const startsWith = (segments, start) => start.every((segment, index) => segments[index] === segment);
	const toolSegments = toolNames.map(segmentsOf);
	const namespaces = new Map();
	function namespaceOf(prefix) {
		if (namespaces.has(prefix)) return namespaces.get(prefix);
		const members = () => {};
		const keys = [];
		const segments = segmentsOf(prefix);
		toolNames.forEach((name, index) => {
			if (toolSegments[index].length <= segments.length || !startsWith(toolSegments[index], segments)) return;
			const key = name.split("__").slice(segments.length).join("__");
			if (keys.includes(key)) return;
			keys.push(key);
			Object.defineProperty(members, key, { value: tools[name], enumerable: true });
		});
		const label = "tools." + prefix;
		const called = () => {
			throw new TypeErrorCtor(
				label + " is a namespace, not a tool: call one of its tools, " + label + "." + keys[0] + "(args). " +
					(hasApi ? 'await api("' + prefix + '") shows them.' : "ALL_TOOLS lists every tool."),
			);
		};
		const value =
			keys.length === 0
				? pendingOf(prefix)
				: guard(
						Object.freeze(members),
						label,
						keys,
						toolsHint(prefix + "__"),
						(property) => namespaceOf(prefix + "__" + property),
						called,
					);
		namespaces.set(prefix, value);
		return value;
	}
	// A name under a pending namespace is a tool that may still arrive: a function calling it by the namespace's name and
	// the rest as written (the host matches that rest to a tool once there, as members are matched), under the longest
	// such namespace. It also holds the names below it (\`tools.mcp.a.b\` for a tool \`a__b\`). A namespace on the way to
	// one (\`mcp\` and \`mcp__docs\` for \`mcp__docs\`) holds such names below it and cannot be called.
	const pendingNamespaces = parse(pendingJson).map((name) => ({ name, segments: segmentsOf(name) }));
	function pendingOf(prefix) {
		const segments = segmentsOf(prefix);
		let under;
		for (const namespace of pendingNamespaces) {
			const below = segments.length > namespace.segments.length && startsWith(segments, namespace.segments);
			if (below && (under === undefined || namespace.segments.length > under.segments.length)) under = namespace;
		}
		if (under === undefined && !pendingNamespaces.some((namespace) => startsWith(namespace.segments, segments))) return undefined;
		const label = "tools." + prefix;
		const target =
			under === undefined
				? () => {}
				: caller("call", [under.name, ...prefix.split("__").slice(under.segments.length)].join("__"));
		return new Proxy(target, {
			get(object, property, receiver) {
				if (typeof property !== "string" || property === "then" || property === "toJSON") return undefined;
				if (under !== undefined && property in object) return Reflect.get(object, property, receiver);
				const found = namespaceOf(prefix + "__" + property);
				if (found === undefined) throw new TypeErrorCtor(label + "." + property + " does not exist.");
				return found;
			},
			apply(object, self, args) {
				if (under !== undefined) return Reflect.apply(object, self, args);
				throw new TypeErrorCtor(label + " is a namespace, not a tool: call one of its tools, " + label + ".<tool>(args).");
			},
		});
	}
	const toolsProxy = guard(tools, "tools", toolNames, toolsHint(""), namespaceOf);

	const globalNamespaces = new Map();
	for (const { name, spread } of parse(globalsJson)) {
		const fn = caller("global", name, spread);
		const dot = name.indexOf(".");
		if (dot === -1) {
			Object.defineProperty(globalThis, name, { value: fn, enumerable: true });
			continue;
		}
		const namespace = name.slice(0, dot);
		if (!globalNamespaces.has(namespace)) globalNamespaces.set(namespace, Object.create(null));
		globalNamespaces.get(namespace)[name.slice(dot + 1)] = fn;
	}
	for (const [namespace, members] of globalNamespaces) {
		Object.freeze(members);
		const value = guard(members, namespace, Object.keys(members));
		Object.defineProperty(globalThis, namespace, { value, enumerable: true });
	}

	// key -> JSON text. Sizes count key and JSON characters.
	const stored = new Map(Object.entries(parse(storeJson)));
	const writes = new Map();
	let storedChars = 0;
	for (const [key, json] of stored) storedChars += key.length + json.length;

	const STORE_HINT =
		"store() is for small state such as IDs or summaries. Show images with image(), keep large data in variables, or write it to a file with a tool.";

	function checkKey(name, key) {
		if (typeof key !== "string") throw new TypeError(name + "() key must be a string");
	}

	function store(key, value) {
		checkKey("store", key);
		const previous = stored.has(key) ? key.length + stored.get(key).length : 0;
		if (value === undefined) {
			stored.delete(key);
			storedChars -= previous;
			writes.set(key, undefined);
			return;
		}
		let json;
		try {
			json = stringify(value);
		} catch (error) {
			throw new TypeError("store(" + stringify(key) + ") value is not JSON-serializable: " + format(error));
		}
		if (json === undefined) {
			throw new TypeError("store(" + stringify(key) + ") value is not JSON-serializable");
		}
		if (json.length > 262144) {
			throw new RangeError(
				"store(" + stringify(key) + ") value has " + json.length + " characters of JSON, more than the limit of 262144. " +
					STORE_HINT,
			);
		}
		const next = storedChars - previous + key.length + json.length;
		if (next > 1048576) {
			throw new RangeError(
				"store is full: stored values would exceed 1048576 characters of JSON. Delete keys with store(key, undefined). " +
					STORE_HINT,
			);
		}
		stored.set(key, json);
		storedChars = next;
		writes.set(key, json);
	}

	function load(key) {
		checkKey("load", key);
		const json = stored.get(key);
		return json === undefined ? undefined : parse(json);
	}

	function serializeWrites() {
		const entries = [];
		for (const [key, json] of writes) entries.push(json === undefined ? [key] : [key, json]);
		return stringify(entries);
	}

	Object.defineProperty(globalThis, "store", { value: store, enumerable: true });
	Object.defineProperty(globalThis, "load", { value: load, enumerable: true });

	let outputChars = 0;
	let outputItems = 0;

	// Past the output limits the script fails: done() reports the error, so catching it does not
	// resume output, and the host ends the script.
	function output(kind, data, mimeType) {
		if (finished) return;
		outputChars += data.length;
		outputItems++;
		if (outputChars > 16777216 || outputItems > 100000) {
			const error = new RangeErrorCtor(
				"script output exceeded the limit of 16777216 characters or 100000 text(), image(), and console calls. " +
					"Print a summary instead, or write large data to a file with a tool.",
			);
			done(false, describeError(error));
			throw error;
		}
		bridge("output", kind, data, mimeType);
	}

	// Primitives become their string form, everything else JSON.
	function outputText(value) {
		if (value === undefined || value === null || typeof value !== "object" && typeof value !== "function") {
			return String(value);
		}
		const json = stringify(value);
		return json === undefined ? String(value) : json;
	}

	function text(value) {
		let rendered;
		try {
			rendered = outputText(value);
		} catch (error) {
			throw new TypeErrorCtor(error instanceof ErrorCtor ? error.message : String(error));
		}
		output("text", rendered);
	}

	function imageUrl(value) {
		if (typeof value === "string") return value;
		if (typeof value !== "object" || value === null || Array.isArray(value)) {
			throw new TypeErrorCtor(${JSON.stringify(L)});
		}
		if (value.image_url !== undefined) {
			if (typeof value.image_url !== "string") throw new TypeErrorCtor(${JSON.stringify(L)});
			return value.image_url;
		}
		if (typeof value.type !== "string") throw new TypeErrorCtor(${JSON.stringify(L)});
		if (value.type !== "image") {
			throw new TypeErrorCtor('image only accepts image blocks, got "' + value.type + '"');
		}
		if (typeof value.data !== "string" || value.data === "") throw new TypeErrorCtor("image expected image block data");
		if (value.data.toLowerCase().startsWith("data:")) return value.data;
		return "data:;base64," + value.data;
	}

	// Base64 of the signatures of the formats providers accept inline (PNG, JPEG except
	// JPEG-LS, GIF, "RIFF....WEBP"). Signatures start at byte 0, so their encodings are prefixes.
	const IMAGE_SIGNATURES = [
		["image/png", /^iVBORw0KGg/],
		["image/jpeg", /^[/]9j[/](?!9)/],
		["image/gif", /^R0lGOD[dl]h/],
		["image/webp", /^UklG.{8}RUJQ/],
	];

	function image(value) {
		const url = imageUrl(value);
		if (url === "") throw new TypeErrorCtor(${JSON.stringify(L)});
		const colon = url.indexOf(":");
		const scheme = colon === -1 ? "" : url.slice(0, colon).toLowerCase();
		if (scheme === "http" || scheme === "https") {
			throw new TypeErrorCtor("remote image URLs are not supported in tool outputs. Pass a base64 data URI instead");
		}
		const comma = url.indexOf(",");
		const header = comma === -1 ? [] : url.slice(colon + 1, comma).split(";");
		if (scheme !== "data" || comma === -1 || header.slice(1).every((part) => part.toLowerCase() !== "base64")) {
			throw new TypeErrorCtor("invalid image output. Pass a base64 data URI instead");
		}
		// Providers reject the whole request on a bad image, and a persisted image block would be
		// resent on every later turn. Line breaks from wrapped base64 are dropped. The declared type
		// is ignored in favor of the detected one, as providers also reject mismatches.
		const data = url.slice(comma + 1).replace(/\\s+/g, "");
		if (data.length % 4 !== 0 || !/^[A-Za-z0-9+/]+={0,2}$/.test(data)) {
			throw new TypeErrorCtor("invalid image output. The image data is not valid base64 (truncated or corrupted?)");
		}
		const head = data.slice(0, 16);
		const signature = IMAGE_SIGNATURES.find(([, pattern]) => pattern.test(head));
		if (!signature) {
			throw new TypeErrorCtor("invalid image output. The image data is not a PNG, JPEG, GIF, or WebP image");
		}
		output("image", data, signature[0]);
	}

	function exit() {
		let writesJson;
		try {
			writesJson = serializeWrites();
		} catch (error) {
			done(false, describeError(error));
			throw EXIT;
		}
		done(true, undefined, writesJson);
		throw EXIT;
	}

	const console = {};
	for (const level of ["log", "info", "warn", "error", "debug"]) {
		console[level] = (...args) => {
			output("console", args.map(format).join(" "));
		};
	}
	Object.freeze(console);

	Object.defineProperty(globalThis, "tools", { value: toolsProxy, enumerable: true });
	Object.defineProperty(globalThis, "ALL_TOOLS", { value: allTools, enumerable: true });
	Object.defineProperty(globalThis, "console", { value: console, enumerable: true });
	Object.defineProperty(globalThis, "text", { value: text, enumerable: true });
	Object.defineProperty(globalThis, "image", { value: image, enumerable: true });
	Object.defineProperty(globalThis, "exit", { value: exit, enumerable: true });

	return {
		settle(id, ok, payload, propertiesJson) {
			const entry = pending.get(id);
			if (!entry) return;
			pending.delete(id);
			if (!ok) {
				const error = new ErrorCtor(payload);
				if (propertiesJson !== undefined) {
					const properties = parse(propertiesJson);
					for (const key of Object.keys(properties)) {
						if (key === "name" || key === "message" || key === "stack") continue;
						Object.defineProperty(error, key, { value: properties[key], writable: true, enumerable: true, configurable: true });
					}
				}
				entry.reject(error);
				return;
			}
			let value;
			try {
				value = payload === undefined ? undefined : parse(payload);
			} catch (error) {
				entry.reject(error);
				return;
			}
			entry.resolve(value);
		},
		run(fn) {
			let promise;
			try {
				promise = fn();
			} catch (error) {
				done(false, describeError(error));
				return;
			}
			promiseThen.call(
				promise,
				(value) => {
					let json;
					try {
						json = serialize(value);
					} catch (error) {
						done(false, describeError(error));
						return;
					}
					done(true, json, serializeWrites());
				},
				(error) => {
					done(false, describeError(error));
				},
			);
		},
		stalled() {
			if (finished || pending.size > 0) return false;
			done(
				false,
				stringify({
					name: "Error",
					message:
						"The script is waiting on a promise that can never settle: no tool call is pending, and timers do not exist here.",
				}),
			);
			return true;
		},
	};
})`;var be=1;function xe(i){let e=2166136261;for(let t=0;t<i.length;t++)e^=i.charCodeAt(t),e=Math.imul(e,16777619);return(e>>>0).toString(16).padStart(8,"0")}var je=xe(W);function Se(i){let e=i>>>0;return()=>{e=e+1831565813>>>0;let t=Math.imul(e^e>>>15,1|e);return t=t+Math.imul(t^t>>>7,61|t)^t,(t^t>>>14)>>>0}}function Ee(i){let e=Se(i.seed^2654435769);return t=>({...se(t),clock_time_get(r,s,n){let o;return i.creating?o=r===0?BigInt(i.seed+1)*1000n:0n:r===0?o=BigInt(Math.round(i.now))*1000000n:o=BigInt(Math.round(i.now-i.startedAt))*1000000n,new DataView(t.buffer).setBigUint64(n,o,!0),0},random_get(r,s){let n=new Uint8Array(t.buffer,r,s);for(let o=0;o<s;o+=4){let a=e();for(let l=0;l<4&&o+l<s;l++)n[o+l]=a>>>l*8}return 0}})}function se(i){return{fd_write(e,t,r,s){let n=new DataView(i.buffer),o=0;for(let a=0;a<r;a++)o+=n.getUint32(t+a*8+4,!0);return n.setUint32(s,o,!0),0}}}function ve(i){let e=i.message?`${i.name}: ${i.message}`:i.name,t=i.stack?.trimEnd();return JSON.stringify({name:i.name,message:i.message,stack:t?`${e}
${t}`:e})}var ke=50;function re(i){return{type:"crash",message:i instanceof Error?`${i.name}: ${i.message}`:String(i)}}async function ne(i){let{data:e,post:t}=i,r=i.maxStackSize??z,s=e.deterministic,n=s&&{creating:!0,startedAt:s.startedAt,now:s.startedAt,seed:s.seed>>>0},o=await U.create({wasm:i.wasm,memoryLimit:e.memoryLimitBytes,maxStackSize:r,interruptHandler:i.shouldInterrupt,wasi:n?Ee(n):se,...n?{timezoneOffset:0,intrinsics:J.ALL&~J.WEAK_REF}:{}});n&&(n.creating=!1);let a=!1,l=0,c=1,u=0,f=new Map,m=w=>{o.withScope(()=>{o.callFunction(_,p,o.newNumber(w.id),w.ok?o.true:o.false,w.payload===void 0?o.undefined:o.newString(w.payload),w.properties===void 0?o.undefined:o.newString(w.properties))}),y()},g={deliver(w){if(!a)try{if(!n){m(w);return}let{seq:x}=w;if(x===void 0||!Number.isInteger(x)||x<c||f.has(x))throw new Error(`Result ${w.id} has sequence number ${x}, expected ${c} or later, once`);f.set(x,w);for(let j=f.get(c);j!==void 0;j=f.get(c))f.delete(c),j.now!==void 0&&Number.isFinite(j.now)&&(n.now=Math.max(n.now,j.now)),u=c,m(j),t({type:"idle",seq:c,issued:l}),c++}catch(x){t(re(x))}},dispose(){a||(a=!0,o.dispose())}},p,_,k,E=o._getExports(),y=()=>{let w=0;for(;E.qjs_is_job_pending();){if(E.qjs_execute_pending_job()<0)throw new Error("Promise job failed");if(++w%ke===0&&i.shouldInterrupt())throw new Error("Execution interrupted")}o.callFunction(k,p).dispose()};try{let w=o.newFunction("bridge",(b,O,P,d)=>{switch(b.toString()){case"call":case"global":l++,t({type:"call",id:O.toNumber(),target:b.toString()==="call"?"tool":"global",name:P.toString(),args:d===void 0||d.isUndefined?void 0:d.toString()});break;case"output":t({type:"output",item:O.toString()==="image"?{type:"image",data:P.toString(),mimeType:d.toString()}:O.toString()==="console"?{type:"text",text:P.toString(),console:!0}:{type:"text",text:P.toString()}});break;case"done":{let S=n?{during:{seq:u,issued:l}}:{};O.toBoolean()?t({type:"done",ok:!0,value:P===void 0||P.isUndefined?void 0:P.toString(),writes:d.toString(),...S}):t({type:"done",ok:!1,error:P.toString(),...S});break}}return o.undefined});p=o.withScope(b=>b.escape(o.callFunction(o.evalCode(W,"codemode-prelude.js"),o.undefined,w,o.newString(JSON.stringify(e.tools)),o.newString(JSON.stringify(e.globals)),o.newString(JSON.stringify(e.store)),o.newString(JSON.stringify(e.pendingNamespaces))))),_=p.getProp("settle");let x=p.getProp("run");if(k=p.getProp("stalled"),n){let b=o.versions,O=i.interruptBudget??"none";t({type:"started",fingerprint:`quickjs-wasi ${b["quickjs-wasi"]}, quickjs ${b.quickjs}, prelude ${je}, deterministic ${be}, stack ${r}, heap ${e.memoryLimitBytes??"none"}, budget ${O}`})}let j;try{j=o.evalCode(`(async () => {${e.code}
})`,"codemode.js")}catch(b){if(!(b instanceof q))throw b;return t({type:"done",ok:!1,error:ve(b)}),g}o.callFunction(x,p,j).dispose(),j.dispose(),y(),n&&t({type:"idle",seq:0,issued:l})}catch(w){t(re(w))}return g}var le=globalThis,v=__codemodeHost;delete le.__codemodeHost;var oe=256*1024,V,ce,R,G=!1;function ie(){if(!V){let i=v.now();V=new WebAssembly.Module(v.wasm()),ce=v.now()-i}return V}function ae(i){return i instanceof Error?`${i.name}: ${i.message}`:String(i)}le.__codemodeWorker={start(i){let e;try{e=ie()}catch(s){v.crash(`Failed to load QuickJS: ${ae(s)}`);return}v.sliceBegin();let t=JSON.parse(i),r=v.memoryLimitBytes();t.memoryLimitBytes=Math.min(t.memoryLimitBytes??r,r),ne({data:t,wasm:e,maxStackSize:oe,shouldInterrupt:()=>v.shouldInterrupt(),post:s=>v.post(JSON.stringify(s))}).then(s=>{v.sliceEnd(),R=s,G&&s.dispose()},s=>{v.sliceEnd(),v.crash(`Failed to start QuickJS: ${ae(s)}`)})},deliver(i){if(!(!R||G)){v.sliceBegin();try{R.deliver(JSON.parse(i))}finally{v.sliceEnd()}}},dispose(){G=!0,R?.dispose(),R=void 0},async probe(i){let e=ie(),t=v.now(),r=await U.create({wasm:e,memoryLimit:i,maxStackSize:oe}),s=v.now()-t;return r.dispose(),JSON.stringify({compileMs:ce,createMs:s})}};})();
