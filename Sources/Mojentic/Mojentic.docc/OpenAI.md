# OpenAI completions

Select an OpenAI API, and keep the model's reasoning between requests.

## Overview

OpenAI has two APIs for completions. ``OpenAIGateway`` supports both, and you
select one with its `api` argument.

| ``OpenAIAPI`` | Endpoint | Use it for |
| ------------- | -------- | ---------- |
| ``OpenAIAPI/responses`` | `/responses` | OpenAI. This is the default. |
| ``OpenAIAPI/chatCompletions`` | `/chat/completions` | Another server that has only Chat Completions. |

OpenAI's newer reasoning models accept function tools only on the Responses API.

## Select the API

```swift
let openAI = LLMBroker(gateway: OpenAIGateway(apiKey: key))
let compatible = LLMBroker(
    gateway: OpenAIGateway(apiKey: key, api: .chatCompletions, baseURL: compatibleServer)
)
```

Select ``OpenAIAPI/chatCompletions`` when `baseURL` points to an
OpenAI-compatible server without `/responses`. The base URL does not select the
API, and neither does the model name. A request that fails is never sent to the
other API. For oMLX, use its own gateway. See <doc:LocalModelsWithOMLX>.

## What each API receives

| ``CompletionConfig`` | Responses | Chat Completions |
| -------------------- | --------- | ---------------- |
| `maxTokens` | `max_output_tokens`, which includes reasoning tokens | `max_tokens`, or `max_completion_tokens` for a registered reasoning model |
| `temperature` | sent | sent. A registered model with a fixed temperature gets that value |
| `topP` | `top_p` | `top_p` |
| `reasoning` | `reasoning.effort` | `reasoning_effort` |
| `retainThinking` | accepted | fails before the request |
| `responseFormat` | `text.format` | `response_format` |
| `numCtx` | not sent | not sent |

On Responses, the gateway sends each control for every model and does not use
``OpenAIModelRegistry``. A model can reject a control. For example,
`gpt-6.2-sol` rejects `temperature`. The provider's HTTP 400 is then the error.

On both APIs, ``ReasoningEffort/disabled`` sends the effort `none`. The cases
`low`, `medium`, `high` and `xhigh` send their own names.
``ReasoningEffort/enabled`` has no OpenAI equivalent and fails before the request.
So does a ``CompletionConfig/reasoningProfile``, and a message that has
``LLMMessage/thinking``.

`extraOptions` replace fields of the request body. They cannot change `store`:
requests to Responses always set `store: false`.

Mojentic sends `strict: false` for each response schema, and for each tool that
does not set ``ToolDescriptor/strict``. Without that field, the Responses API
changes or rejects ordinary schemas.

## Keep reasoning between requests

A Responses answer contains the model's reasoning in encrypted form. The model
can use it in the next request only if that request repeats the answer's items,
unchanged and in order. If an item is missing, the API continues without the
reasoning, and usually does not report it.

Mojentic keeps the items in ``LLMGatewayResponse/nativeItems`` and
``LLMMessage/nativeItems``:

- ``LLMBroker`` always sends them back inside a tool loop. There is no setting.
- ``ChatSession`` keeps them across user turns when
  ``CompletionConfig/retainThinking`` is `true`. It then also keeps the turn's
  tool calls and results.
- Every other gateway ignores them, and uses the content and the tool calls.

If you keep the history yourself, copy the items to the assistant message:

```swift
let response = try await broker.generateResponse(
    model: "gpt-6.2-sol", messages: messages, tools: tools
)
let assistant = LLMMessage.assistant(
    response.content, toolCalls: response.toolCalls, nativeItems: response.nativeItems
)
```

> Important: Native items take the place of the content and the tool calls in the
> request. If you edit an assistant message, remove its native items. Otherwise
> the API receives the original text.

Reasoning is tied to everything before it. If you remove or change an earlier
message, or change the system prompt, the API discards the reasoning that
follows. It also discards reasoning from another model. The answer is still
successful. When the API reports the loss, the response metadata has the reasons
under `input_transformations`, and the gateway logs a warning.

A `reasoning` item without `encrypted_content` fails before the request with
``MojenticError/invalidArgument(message:)``.

The items are private. Descriptions, logs, traces and errors show none of their
content. `Codable` does include them, so that a saved conversation can continue.
A caller-owned capture of recovery attempts records complete requests and
responses, so it contains them too.

## Read the finish reason

The Responses API has no finish reason, so the gateway derives one.

| Response | ``FinishReason`` | `providerFinishReason` |
| -------- | ---------------- | ---------------------- |
| completed | `stop` | `stop` |
| completed, with a function call | `toolCalls` | `tool_calls` |
| completed, with a refusal | `refusal` | `refusal` |
| incomplete, output limit reached | `length` | `length` |
| incomplete, content filter | `contentFilter` | `content_filter` |
| incomplete, any other reason | `other` | that reason |

The text of a refusal is in the response metadata under `refusal`. Tool calls are
present only with `toolCalls`, so a truncated call never runs.

Streams, structured output and requests with `retainThinking` fail with
``MojenticError/incompleteCompletion(_:)`` for a refusal or an incomplete
response. An ordinary ``LLMBroker/complete(model:messages:tools:config:context:)``
returns it, so check ``LLMResponse/finishReason``. A failed response is
``MojenticError/providerError(status:detail:)``.

The metadata also has the response's `id`, its `status`, and the provider's
complete `usage` object.

## Recover from failures

A ``CompletionRecoveryPolicy`` works with both APIs. See
<doc:BufferedCompletionRecovery> and <doc:StreamingCompletionRecovery>.
``OpenAIGateway/recoveryCapabilities(for:)`` gives the documented facilities of
each API.

## Run the example

The example runs a tool call in two rounds, with an ordinary call and with a
stream. It uses tokens on your account.

```bash
swift run OpenAIResponsesTools gpt-6.2-sol
```
