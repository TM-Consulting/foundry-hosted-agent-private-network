"""Hosted agent that writes, reads and lists blobs in a private storage account with its own identity."""
import asyncio
import json
import os
import socket
from urllib.parse import urlparse

from azure.ai.agentserver.responses import (
    CreateResponse, ResponseContext, ResponsesAgentServerHost, ResponsesServerOptions, TextResponse,
)
from azure.ai.projects import AIProjectClient
from azure.identity import DefaultAzureCredential
from azure.storage.blob import ContainerClient

_model = os.environ["AZURE_AI_MODEL_DEPLOYMENT_NAME"]
_container_url = os.environ["CONTAINER_URL"]
_credential = DefaultAzureCredential()
_responses = AIProjectClient(
    endpoint=os.environ["FOUNDRY_PROJECT_ENDPOINT"], credential=_credential
).get_openai_client().responses
_container = ContainerClient.from_container_url(_container_url, credential=_credential)


def write_file(name: str, content: str) -> dict:
    _container.upload_blob(name, content.encode(), overwrite=True)
    return {"written": name, "bytes": len(content.encode())}


def read_file(name: str) -> dict:
    return {"name": name, "content": _container.download_blob(name).readall().decode("utf-8", "replace")[:20000]}


def list_files() -> dict:
    host = urlparse(_container_url).hostname
    # storage_ip shows whether the private endpoint was used
    return {"files": [b.name for b in _container.list_blobs()], "storage_ip": socket.gethostbyname(host)}


FUNCS = {"write_file": write_file, "read_file": read_file, "list_files": list_files}


def _tool(name: str, description: str, *params: str) -> dict:
    return {"type": "function", "name": name, "description": description, "strict": True,
            "parameters": {"type": "object", "properties": {p: {"type": "string"} for p in params},
                           "required": list(params), "additionalProperties": False}}


TOOLS = [
    _tool("write_file", "Create or overwrite a text file in storage.", "name", "content"),
    _tool("read_file", "Read a text file from storage.", "name"),
    _tool("list_files", "List the files in storage and show the storage IP address."),
]


def _run(user_input: str) -> str:
    items = [{"role": "user", "content": user_input}]
    trace = []
    for _ in range(6):
        r = _responses.create(model=_model, input=items, tools=TOOLS, store=False,
                              include=["reasoning.encrypted_content"],
                              instructions="You manage files in storage using the tools. Report tool errors verbatim.")
        calls = [o for o in r.output if o.type == "function_call"]
        if not calls:
            return r.output_text + "\n\ntool results: " + json.dumps(trace)
        items += [o.model_dump(exclude_none=True) for o in r.output]
        for c in calls:
            try:
                result = FUNCS[c.name](**json.loads(c.arguments))
            except Exception as exc:  # the error is part of the test result
                result = {"error": f"{type(exc).__name__}: {exc}"}
            trace.append({c.name: result})
            items.append({"type": "function_call_output", "call_id": c.call_id, "output": json.dumps(result)})
    return "stopped after 6 tool rounds: " + json.dumps(trace)


app = ResponsesAgentServerHost(options=ResponsesServerOptions())


@app.response_handler
async def handler(request: CreateResponse, context: ResponseContext, _cancel: asyncio.Event):
    text = await context.get_input_text() or "List the files."
    out = await asyncio.get_running_loop().run_in_executor(None, _run, text)
    return TextResponse(context, request, text=out)


app.run()
