using Test
using EasyContext
using PromptingTools
using HTTP
using EasyContext: TokenBasedCutter, force_shrink!, should_cut, create_user_message,
                   create_AI_message, create_tool_message, Session, estimate_conversation_tokens,
                   get_effective_limit, recover_from_overflow!,
                   _is_context_overflow_error, parse_context_overflow, image_count_excess, release_older_media!

# Stays offline: every conversation here is a single user turn, so force_shrink! has
# no earlier history to summarize and goes straight to truncation. History cutting
# is covered by test_compaction.jl, which owns that path.
_cutter(; kwargs...) = TokenBasedCutter(; model="claude-sonnet-4", kwargs...)

_chars(conv) = sum(m -> length(m.content), conv.messages; init=0)

@testset "context overflow detection" begin
    @testset "parses the counts the cutter cannot otherwise learn" begin
        # The exact error that motivated this path. On a FAILED call these numbers are
        # the only observation of the real context size — successes never happen here.
        real = "API Error (400): prompt is too long: 4210492 tokens > 1000000 maximum"
        @test _is_context_overflow_error(real)
        @test parse_context_overflow(real) == (used=4_210_492, limit=1_000_000)

        openai = "This model's maximum context length is 128000 tokens. However, your messages resulted in 189234 tokens. Please reduce the length of the messages."
        @test _is_context_overflow_error(openai)
        @test parse_context_overflow(openai) == (used=189_234, limit=128_000)

        @test parse_context_overflow("prompt is too long: 1,210,492 tokens > 200,000 maximum") ==
              (used=1_210_492, limit=200_000)

        google = "API Error (400): The input token count (1234567) exceeds the maximum number of tokens allowed (1048576)."
        @test _is_context_overflow_error(google)
        @test parse_context_overflow(google) == (used=1_234_567, limit=1_048_576)

        google_no_used = "API Error (400): The input token count exceeds the maximum number of tokens allowed (1048576)."
        @test _is_context_overflow_error(google_no_used)
        @test parse_context_overflow(google_no_used) == (used=0, limit=1_048_576)
    end

    @testset "does not claim unrelated errors" begin
        # A false positive would summarize and truncate history to "fix" something
        # shrinking cannot fix — including byte/media size limits.
        for msg in ("API Error (429): rate_limit exceeded", "API Error (503): service unavailable",
                    "stream stalled", "econnreset", "invalid api key",
                    "API Error (413): request too large: image exceeds 5MB",
                    "API Error (400): Request payload size exceeds the limit: 20971520 bytes.",
                    "API Error (400): The output token count (4000) exceeds the maximum number of tokens allowed (1000).")
            @test !_is_context_overflow_error(msg)
        end
    end

    @testset "overflow without parsable numbers" begin
        @test _is_context_overflow_error("context_length_exceeded")
        @test parse_context_overflow("context_length_exceeded") === nothing
    end
end

@testset "recover_from_overflow!" begin
    # Guards the decision the retry hangs on: recover (true) vs. rethrow (false).
    OVERFLOW = ErrorException("API Error (400): prompt is too long: 4210492 tokens > 1000000 maximum")
    _cb(chunks...) = (c = PromptingTools.StreamCallback();
                      for t in chunks; push!(c.chunks, PromptingTools.StreamChunk(nothing, t, nothing)) end; c)
    _big() = Session(messages=[create_user_message(repeat("x", 5_400_000))])

    @testset "shrinks and asks for the resend" begin
        conv, cutter, retries, statuses = _big(), _cutter(), String[], String[]
        before = _chars(conv)
        @test recover_from_overflow!(OVERFLOW, cutter, conv, _cb();
            on_status=s -> push!(statuses, s),
            on_retry=(a, m, s, msg) -> push!(retries, msg))
        @test _chars(conv) < before                       # the resend carries less
        @test length(retries) == 1                        # the user is told why
        @test statuses == ["COMPACTING", "WORKING"]
    end

    @testset "never resends after content already streamed" begin
        # The user saw output from this attempt; a resend would duplicate it and mix
        # two attempts in the extractor.
        conv = _big()
        before = _chars(conv)
        @test !recover_from_overflow!(OVERFLOW, _cutter(), conv, _cb("partial answer"))
        @test _chars(conv) == before                      # and the session is untouched
    end

    @testset "declines what shrinking cannot fix" begin
        @test !recover_from_overflow!(OVERFLOW, nothing, _big(), _cb())                # no cutter
        # A user stop wins even when it arrives wrapped in something that reads like an
        # overflow — compacting on the way out would mutate the session as it shuts down.
        @test !recover_from_overflow!(InterruptException(), _cutter(), _big(), _cb())
        wrapped_stop = HTTP.RequestError("prompt is too long: 4210492 tokens > 1000000 maximum", InterruptException())
        @test EasyContext._is_context_overflow_error(wrapped_stop)   # it DOES read as overflow
        @test !recover_from_overflow!(wrapped_stop, _cutter(), _big(), _cb())
        @test !recover_from_overflow!(ErrorException("API Error (429): rate limit"), _cutter(), _big(), _cb())
        # Nothing left to free: returning true here would resend the same payload forever.
        tiny = Session(messages=[create_user_message("hi")])
        @test !recover_from_overflow!(OVERFLOW, _cutter(), tiny, _cb())
    end

    @testset "a failing on_retry callback does not sink the recovery" begin
        @test recover_from_overflow!(OVERFLOW, _cutter(), _big(), _cb();
            on_retry=(a, m, s, msg) -> error("UI gone"))
    end
end

@testset "force_shrink!" begin
    LIMIT = 1_000_000

    @testset "recovers a first-call overflow the normal path cannot" begin
        conv = Session(messages=[create_user_message(repeat("x", 5_400_000))])  # a pasted paper
        cutter = _cutter()
        # Precondition: should_cut needs a real-usage anchor, and anchors only come
        # from SUCCESSFUL calls — so auto-compaction can never fire here.
        @test !should_cut(cutter, conv)

        @test force_shrink!(cutter, conv, 4_210_492, LIMIT)
        @test estimate_conversation_tokens(cutter, conv) < LIMIT
    end

    @testset "reports no progress instead of looping" begin
        # The retry is driven by this Bool: returning true when nothing shrank would
        # resend the same oversized payload forever.
        conv = Session(messages=[create_user_message(repeat("x", 5_400_000))])
        cutter = _cutter()
        @test force_shrink!(cutter, conv, 4_210_492, LIMIT)
        @test !force_shrink!(cutter, conv, 0, LIMIT)          # already at the cap
        @test !force_shrink!(_cutter(), Session(messages=[create_user_message("tiny")]), 0, LIMIT)
    end

    @testset "the enforced limit belongs to the model that hit it" begin
        # A per-key/per-tier cap is invisible to our model table, so remember it —
        # but pinning it permanently would keep compacting a 200K model at 50K after
        # the user switches away from the model that was actually capped.
        cutter = _cutter()
        force_shrink!(cutter, Session(messages=[create_user_message(repeat("z", 400_000))]), 0, 50_000)
        @test get_effective_limit(cutter) == 50_000
        cutter.model = "claude-opus-4"
        @test get_effective_limit(cutter) > 50_000
    end

    @testset "an explicit context_limit is never clobbered" begin
        cutter = _cutter(context_limit=150_000)
        force_shrink!(cutter, Session(messages=[create_user_message(repeat("z", 400_000))]), 0, 900_000)
        @test cutter.context_limit == 150_000
    end


    @testset "tool pairing and roles survive truncation" begin
        # Truncation edits content in place; losing a tool_call_id or reordering roles
        # would turn the overflow 400 into a permanent malformed-request 400.
        conv = Session(messages=[create_user_message("go"),
                                 create_AI_message("calling"; tool_calls=[Dict{String,Any}("id" => "call_1")]),
                                 create_tool_message(repeat("R", 300_000), "call_1")])
        before = length(conv.messages[3].content)
        # The turn fits the kept window at this limit (no cut); only the message cap bites.
        @test force_shrink!(_cutter(context_limit=LIMIT), conv, 4_000_000, LIMIT)
        @test length(conv.messages[3].content) < before     # the truncation did happen
        @test occursin("characters dropped", conv.messages[3].content)
        @test [m.role for m in conv.messages] == [:user, :assistant, :tool]
        @test conv.messages[3].tool_call_id == "call_1"
        @test conv.messages[2].tool_calls[1]["id"] == "call_1"
    end

    @testset "degenerate limits fail cleanly rather than throw" begin
        # An error-handling path must not raise a second error.
        for limit in (0, 1, 100, 4_000)
            conv = Session(messages=[create_user_message(repeat("q", 100_000))])
            @test force_shrink!(_cutter(), conv, 0, limit) isa Bool
        end
    end
end

@testset "DeepInfra input budget and media overflow recovery" begin
    error_text = "This model's maximum context length is 262144 tokens. However, you requested 65536 output tokens and your prompt contains at least 196609 input tokens, for a total of at least 262145 tokens."
    @test parse_context_overflow(error_text) == (used=196_609, limit=196_608)
    @test parse_context_overflow(replace(error_text, "at least " => "")) == (used=196_609, limit=196_608)
    @test parse_context_overflow(replace(error_text, "65536" => "262144")) === nothing
    conv = Session(messages=[create_user_message("Task"),
        create_tool_message("old.png", "old"; images_base64=["data:image/png;base64,b2xk"]),
        create_AI_message("Inspect another image"),
        create_tool_message("current.png", "current"; images_base64=["data:image/png;base64,bmV3"])])
    cutter = TokenBasedCutter(model="test", context_limit=200_000)
    cb = PromptingTools.StreamCallback()
    @test recover_from_overflow!(ErrorException(error_text), cutter, conv, cb)
    @test cutter.enforced_limit == ("test" => 196_608)
    @test get_effective_limit(cutter) == 196_608
    @test isempty(conv.messages[2].context)
    @test occursin("reread", conv.messages[2].content)
    @test conv.messages[end].context["base64img_1"] == "data:image/png;base64,bmV3"
    # No more removable media: do not resend the identical payload forever.
    @test !recover_from_overflow!(ErrorException(error_text), cutter, conv, cb)
end

@testset "image count limit recovery" begin
    # The shape OpenRouter.jl throws for a non-2xx response.
    count_error = HTTP.RequestError(HTTP.Request("POST", "/"), "API Error (400): Too many images in request: 31 > 30")
    @test !_is_context_overflow_error(count_error)
    pdf = "data:application/pdf;base64,cGRm"
    conv = Session(messages=[create_user_message("Task"),
        create_tool_message("old.png", "old"; images_base64=["data:image/png;base64,b2xk"]),
        create_tool_message("doc.pdf", "doc"; documents_base64=[pdf]),
        create_AI_message("Inspect another image"),
        create_tool_message("current.png", "current"; images_base64=["data:image/png;base64,bmV3"])])
    cb = PromptingTools.StreamCallback()
    cutter = TokenBasedCutter(model="test", context_limit=200_000)
    @test !recover_from_overflow!(count_error, nothing, conv, cb)  # no cutter = not the owning session
    @test haskey(conv.messages[2].context, "base64img_1")
    @test recover_from_overflow!(count_error, cutter, conv, cb)
    @test isempty(conv.messages[2].context)
    @test conv.messages[3].context["base64doc_1"] == pdf  # documents are not images: kept
    @test conv.messages[end].context["base64img_1"] == "data:image/png;base64,bmV3"
    @test !recover_from_overflow!(count_error, cutter, conv, cb)  # nothing left to release ⇒ rethrow

    @testset "releases only the excess, oldest first" begin
        img(i) = create_tool_message("$i.png", "t$i"; images_base64=["data:image/png;base64,$i"])
        conv = Session(messages=[create_user_message("Task"), img(1), img(2), img(3), img(4)])
        @test release_older_media!(conv; prefix="data:image/", need=2)
        @test isempty(conv.messages[2].context) && isempty(conv.messages[3].context)
        @test haskey(conv.messages[4].context, "base64img_1")
    end

    @testset "touches nothing when the excess cannot be released" begin
        conv = Session(messages=[create_user_message("Task"),
            create_tool_message("old.png", "old"; images_base64=["data:image/png;base64,b2xk"]),
            create_tool_message("batch", "new"; images_base64=fill("data:image/png;base64,bmV3", 31))])
        big = HTTP.RequestError(HTTP.Request("POST", "/"), "API Error (400): Too many images in request: 32 > 30")
        @test !recover_from_overflow!(big, cutter, conv, cb)
        @test haskey(conv.messages[2].context, "base64img_1")
    end

    @testset "only the exact provider shape counts" begin
        for msg in ("API Error (429): too many images uploaded today", "quoted: too many images in request",
                    "Too many images in request: 30 > 30")
            @test image_count_excess(ErrorException(msg)) === nothing
        end
        @test image_count_excess(count_error) == 1
    end
end

@testset "recover_from_rejected_reasoning!" begin
    using EasyContext: recover_from_rejected_reasoning!, _is_reasoning_replay_error
    _cb(chunks...) = (c = PromptingTools.StreamCallback();
                      for t in chunks; push!(c.chunks, PromptingTools.StreamChunk(nothing, t, nothing)) end; c)
    SIG = ErrorException("API Error (400): messages.1.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation.")
    ENC = ErrorException("API Error (400): {\"error\":{\"code\":\"invalid_encrypted_content\",\"message\":\"The encrypted content gAAA could not be verified.\"}}")
    _conv() = Session(messages=[create_user_message("hi"),
        create_AI_message("ok"; reasoning="think", reasoning_model="m",
            reasoning_items=Any[Dict{String,Any}("type" => "thinking", "thinking" => "think", "signature" => "s")])])

    @test _is_reasoning_replay_error(SIG) && _is_reasoning_replay_error(ENC)
    @test _is_reasoning_replay_error("thinking_signature_invalid")
    @test _is_reasoning_replay_error("API Error (400): The encrypted content gAAAAAB...xyz could not be verified.")
    @test !_is_reasoning_replay_error("API Error (400): prompt is too long: 5 tokens > 4 maximum")
    @test !_is_reasoning_replay_error("API Error (429): rate limit")
    @test _is_reasoning_replay_error("API Error (400): `thinking` or `redacted_thinking` blocks in the latest assistant message cannot be modified.")
    @test !_is_reasoning_replay_error("API Error (400): Invalid thinking configuration: budget cannot be modified")
    @test !_is_reasoning_replay_error("API Error (401): invalid signature on request")

    for e in (SIG, ENC)
        conv = _conv()
        shared = conv.messages[2]                                        # e.g. held by the real session
        @test recover_from_rejected_reasoning!(e, conv, _cb())
        @test shared.reasoning_items !== nothing                         # replaced, not mutated
        @test conv.messages[2].reasoning_items === nothing && conv.messages[2].reasoning_model === nothing
        @test conv.messages[2].reasoning == "think"                      # readable text survives
        @test !recover_from_rejected_reasoning!(e, conv, _cb())          # nothing left to drop: no resend loop
    end
    conv = _conv()
    @test !recover_from_rejected_reasoning!(SIG, conv, _cb("partial"))  # output already streamed
    @test !recover_from_rejected_reasoning!(ErrorException("API Error (500): boom"), conv, _cb())
    @test conv.messages[2].reasoning_items !== nothing
end

@testset "text-only model: images left out of the request" begin
    using EasyContext: _is_image_input_unsupported, without_images, has_images, is_text_only_model, mark_text_only_model!
    using OpenRouter: UserMessage, ToolMessage
    for msg in ("API Error (400): Image input is not supported for this model",
                "API Error (404): No endpoints found that support image input",
                "API Error (400): deepseek-chat is not a multimodal model",
                "API Error (422): unknown variant `image_url`, expected `text`")
        @test _is_image_input_unsupported(ErrorException(msg))
    end
    @test !_is_image_input_unsupported(ErrorException("API Error (400): prompt is too long"))
    @test !_is_image_input_unsupported(ErrorException("API Error (400): model does not support image format image/tiff"))
    img = "data:image/png;base64,AAAA"
    msgs = [UserMessage(content="", image_data=[img]), ToolMessage(content="shot", tool_call_id="c", image_data=[img]), UserMessage(content="hi")]
    out = without_images(msgs)
    @test !any(has_images, out) && all(has_images, msgs[1:2])     # the originals keep theirs
    @test occursin("cannot read images", out[1].content) && startswith(out[2].content, "shot") && out[2].tool_call_id == "c"
    @test out[3] === msgs[3]
    @test !is_text_only_model("x/text-only-test")
    mark_text_only_model!("x/text-only-test")
    @test is_text_only_model("x/text-only-test")
end

@testset "too much audio: request resent without it" begin
    using EasyContext: _is_audio_too_large, without_audio, has_audio
    using OpenRouter: UserMessage, ToolMessage
    @test _is_audio_too_large(ErrorException("""API Error (400): {"error":{"message":"The combined audio input is too large.","code":"audio_too_large"}}"""))
    @test !_is_audio_too_large(ErrorException("API Error (400): prompt is too long"))
    wav = "data:audio/wav;base64,AAAA"
    msgs = [ToolMessage(content="clip", tool_call_id="c", image_data=["data:image/png;base64,AAAA"], audio_data=[wav]), UserMessage(content="hi")]
    out = without_audio(msgs)
    @test !any(has_audio, out) && has_audio(msgs[1])     # stored history keeps it
    @test startswith(out[1].content, "clip") && occursin("Audio not sent", out[1].content)
    @test out[1].tool_call_id == "c" && out[1].image_data == msgs[1].image_data
    @test out[2] === msgs[2]
end
