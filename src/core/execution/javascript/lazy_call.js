// Trusted factory: neither the host capability nor the argument encoder escapes.
((host_call, remaining_calls) => {
    "use strict";
    const apply = Reflect.apply;
    const promise_then = Promise.prototype.then;
    const promise_proto = Promise.prototype;
    const object_proto = Object.prototype;
    const descriptor = Object.getOwnPropertyDescriptor;
    const prototype = Object.getPrototypeOf;
    const freeze = Object.freeze;
    const ArgumentError = TypeError;
    const BudgetError = RangeError;
    const is_array = Array.isArray;
    const PromiseType = Promise;
    const promise_all = Promise.all;
    const filter_schema = {
        type: "object",
        properties: { match: { type: "boolean" }, reason: { type: "string" } },
        required: ["match", "reason"],
        additionalProperties: false,
    };

    // C supplies this captured replacer directly to its JSON encoder. Keeping
    // validation in one JS frame avoids nested interpreter calls exhausting
    // the fixed stack bound in unoptimized, sanitizer-enabled engine builds.
    function args_replacer(key, value) {
        // Check both the source and toJSON replacement, including the root.
        const source = this[key];
        for (let i = 0; i < 2; i++) {
            const candidate = i === 0 ? source : value;
            if (candidate === null || (typeof candidate !== "object" && typeof candidate !== "function")) continue;
            // Inherited Object.prototype accessors remain inert, just as they
            // do during host envelope settlement. Custom prototypes count.
            for (let current = candidate; current !== null && current !== object_proto; current = prototype(current)) {
                if (current === promise_proto) throw new ArgumentError("await the tool result before passing it as an argument");
                const property = descriptor(current, "then");
                if (property) {
                    const then = property.get ? apply(property.get, candidate, []) : property.value;
                    if (typeof then === "function") throw new ArgumentError("await the tool result before passing it as an argument");
                    break;
                }
            }
        }
        return value;
    }

    function call(name, args) {
        // Issuing, including validation and serialization, happens now. Only
        // consumption of the private promise waits for host settlement.
        if (arguments.length !== 2) throw new ArgumentError("tools.call requires a name and an arguments object");
        const promise = host_call(name, args);
        return freeze({
            __proto__: null,
            then(on_fulfilled, on_rejected) {
                return apply(promise_then, promise, [on_fulfilled, on_rejected]);
            }
        });
    }

    async function map(items, prompt, schema) {
        if (!is_array(items)) throw new ArgumentError("llm items must be an array");
        const count = items.length;
        if (count > remaining_calls()) throw new BudgetError("llm helper exceeds remaining tool call budget; split across actions");
        const ids = [];
        const calls = [];
        for (let i = 0; i < count; i++) {
            const item = items[i];
            const plain = typeof item === "string";
            const id = plain ? i : item?.id !== undefined ? item.id : item?.path;
            const text = plain ? item : item?.text;
            if (id === undefined || typeof text !== "string") throw new ArgumentError("llm item must be a string, {id, text}, or {path, text}");
            ids[i] = id;
            calls[i] = call("ask_model", { prompt, input: text, schema });
        }
        const replies = await apply(promise_all, PromiseType, [calls]);
        for (let i = 0; i < count; i++) {
            const reply = replies[i];
            replies[i] = reply.ok
                ? { id: ids[i], ok: true, data: reply.result.json }
                : { id: ids[i], ok: false, error: reply.result };
        }
        return replies;
    }

    async function filter(items, question) {
        const replies = await map(items, question, filter_schema);
        const matches = [];
        const failed = [];
        for (let i = 0; i < replies.length; i++) {
            const reply = replies[i];
            if (!reply.ok) failed[failed.length] = { id: reply.id, error: reply.error };
            else if (reply.data.match) matches[matches.length] = { id: reply.id, reason: reply.data.reason };
        }
        return { matches, failed };
    }

    return [call, args_replacer, freeze({ __proto__: null, map, filter })];
})
