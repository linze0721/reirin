def _reirin_llm_factory(call, remaining_calls, length=len, indexes=enumerate,
                        instance=isinstance, string_type=str, error=ValueError):
    filter_schema = {
        "type": "object",
        "properties": {"match": {"type": "boolean"}, "reason": {"type": "string"}},
        "required": ["match", "reason"],
        "additionalProperties": False,
    }

    def map(items, prompt, schema):
        if length(items) > remaining_calls():
            raise error("llm helper exceeds remaining tool call budget; split across actions")
        pending = []
        for i, item in indexes(items):
            if instance(item, string_type):
                id, text = i, item
            elif "id" in item or "path" in item:
                id, text = item["id"] if "id" in item else item["path"], item.get("text")
                if not instance(text, string_type):
                    raise error("llm item must be a string, {id, text}, or {path, text}")
            else:
                raise error("llm item must be a string, {id, text}, or {path, text}")
            pending.append((id, call("ask_model", {"prompt": prompt, "input": text, "schema": schema})))
        replies = []
        for id, reply in pending:
            if reply["ok"]:
                replies.append({"id": id, "ok": True, "data": reply["result"]["json"]})
            else:
                replies.append({"id": id, "ok": False, "error": reply["result"]})
        return replies

    def filter(items, question):
        matches, failed = [], []
        for reply in map(items, question, filter_schema):
            if not reply["ok"]:
                failed.append({"id": reply["id"], "error": reply["error"]})
            elif reply["data"]["match"]:
                matches.append({"id": reply["id"], "reason": reply["data"]["reason"]})
        return {"matches": matches, "failed": failed}

    return map, filter
