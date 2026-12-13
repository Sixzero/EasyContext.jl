using UUIDs
import PromptingTools: aigenerate
using HTTP: RequestError
using OpenRouter: Tool

export FluidAgent, work, create_FluidAgent, to_native_tools, recover_from_overflow!, recover_from_rejected_reasoning!, StreamDroppedError

# Check if exception is InterruptException (direct or wrapped in HTTP.RequestError)
is_interrupt(e::InterruptException) = true
is_interrupt(e::RequestError) = e.error isa InterruptException
is_interrupt(e) = false

# Metadata and reasoning-only chunks don't commit an answer. Text can already
# have run textual tools; tool deltas can already be visible in the UI.
function has_partial_answer(cb)
    cb.schema === nothing && return !isempty(cb)
    any(cb.chunks) do chunk
        text = OpenRouter.extract_content(cb.schema, chunk; include_thinking=false)
        (text !== nothing && !isempty(text)) || !isempty(OpenRouter.extract_tool_deltas(cb.schema, chunk))
    end
end

abstract type AbstractAgent end

# A reply cut off by the output-token limit with no tool call is unfinished work, not an
# answer. Thinking is not replayed to the provider, so the nudge asks for smaller steps.
const MAX_TRUNCATIONS = 2
const TRUNCATION_NUDGE = "[SYSTEM] Your last reply was cut off by the output-token limit before you called a tool, so nothing was run and its reasoning is lost. Work in smaller steps: call a tool now (write a draft, run a check) instead of reasoning everything through in one reply."

# The provider (or the proxy in front of it) can drop a stream mid-reply (EOF, reset,
# overloaded mid-stream). `_aigen_with_retry` can't resend once chunks streamed, but
# nothing has run yet (tools start only after a complete response), so the loop retries:
# `midstream=:continue` keeps the partial reply and asks the model to go on (a chat, where
# the user already saw it); `:resend` drops it and asks again (callers that only read the
# returned response — a continuation would hand them just the tail of the answer).
const MAX_MIDSTREAM_RESUMES = 2
const MIDSTREAM_NUDGE = "[SYSTEM] The connection to the model dropped in the middle of your last reply: the cut-off text above is all that arrived, and no tool call from it ran. Continue from where it stopped, without repeating what is already there."

"""A reply dropped mid-stream again after every automatic resume."""
struct StreamDroppedError <: Exception
    cause::Any
    resumes::Int
end
Base.showerror(io::IO, e::StreamDroppedError) =
    print(io, "Stream dropped mid-reply after $(e.resumes) automatic resumes: ", sprint(showerror, e.cause))

# Transient, already streaming (no resend possible at the HTTP layer), and not a stall
# (stalls cost a full idle window per attempt; they keep their own message).
is_midstream_drop(e, cb) = !is_interrupt(e) && !(e isa ModelRefusalError) && !isempty(cb) &&
    _is_transient_error(e) && !_is_stall_error(e)

"""
FluidAgent manages a set of tools and executes them using LLM guidance.
"""
@kwdef mutable struct FluidAgent <: AbstractAgent
    tools::Vector
    model::Union{String,ModelConfig} = "claude"
    workspace::String = pwd()
    extractor_type  # Required - provide NativeCallExtractor or other AbstractExtractor implementation
    sys_msg::AbstractSysMessage=SysMessageV1()
    # Optional post-processors applied right before each LLM call (e.g. per-agent prompt/schema overrides):
    # sysmsg_patch(content::String)::String, native_tools_patch(tools::Vector{Tool})::Vector{Tool}.
    sysmsg_patch::Union{Nothing,Function} = nothing
    native_tools_patch::Union{Nothing,Function} = nothing
end

# create_FluidAgent to prevent conflict with the constructor
function create_FluidAgent(model::Union{String, ModelConfig}="claude"; sys_msg::String="You are a helpful assistant.", tools::Vector, extractor_type, custom_system_message::Union{String, Nothing}=nothing)
    sys_msg_v2 = SysMessageV2(; sys_msg, custom_system_message)
    agent = FluidAgent(; tools, model, extractor_type, sys_msg=sys_msg_v2)
    agent
end

# New function that directly accepts a system message object
function create_FluidAgent_with_sysmsg(model::Union{String, ModelConfig}, sysmsg::AbstractSysMessage; tools::Vector, extractor_type)
    agent = FluidAgent(; tools, model, extractor_type, sys_msg=sysmsg)
    agent
end

"""Convert a single tool entry to OpenRouter.Tool(s). Returns vector (tool groups yield multiple).
Override in downstream packages for tool groups, MCP tools, etc."""
to_native_tools(tool) = to_native_tools_from_schema(get_tool_schema(tool))
to_native_tools_from_schema(::Nothing) = Tool[]
to_native_tools_from_schema(schema::ToolSchema) = [to_openrouter_tool(schema)]
to_native_tools_from_schema(nt::NamedTuple) = [to_openrouter_tool(nt)]

"""Convert agent's tools to OpenRouter.Tool vector for native API tool calling."""
function get_native_tools(agent::FluidAgent)
    tools = Tool[]
    for tool in agent.tools
        append!(tools, to_native_tools(tool))
    end
    agent.native_tools_patch === nothing ? tools : agent.native_tools_patch(tools)
end
"""
Apply thinking API parameters for Claude models
"""
function apply_thinking_kwargs(api_kwargs::NamedTuple, model::String, thinking::Union{Nothing,Int}=nothing)
    # Only apply thinking for Claude models
    if !startswith(model, "claude") || thinking === nothing
        return api_kwargs
    end
    
    # Add thinking configuration
    thinking_config = (; type = "enabled", budget_tokens = thinking)
    
    # When thinking is enabled:
    # 1. Add thinking configuration
    # 2. Remove temperature and top_p as they're not allowed with thinking
    # max_tokens is left unset: OpenRouter.jl defaults it to the model's catalog
    # max output (>= thinking budget for all current Claude models).
    filtered_kwargs = NamedTuple(
        k => v for (k, v) in pairs(api_kwargs) if k != :temperature && k != :top_p
    )
    
    merge(filtered_kwargs, (; thinking = thinking_config))
end
# collect_execution_results(tasks) is defined in transform/source_format.jl
# collect_execution_results(extractor) is overloaded per extractor type (e.g. CallExtractor)

"""
Save partial AI content on interrupt. Appends [interrupted] marker.
If no AI content generated, appends [interrupted] to last user message.
"""
function save_interrupted_content!(session::Session, extractor::Union{AbstractExtractor, Nothing})
    partial_content = isnothing(extractor) || !hasproperty(extractor, :full_content) ? "" : extractor.full_content
    if !isempty(strip(partial_content))
        push_message!(session, create_AI_message(partial_content * "\n[interrupted]"))
    elseif !isempty(session.messages) && session.messages[end].role == :user
        session.messages[end].content *= " [interrupted]"
    end
end

"""Persist a native tool turn only after every tool result was collected."""
function commit_native_tool_turn!(collect_results::Function, session::Session, ai_msg::Message)
    tool_msgs = collect_results()
    push_message!(session, ai_msg)
    for tm in tool_msgs
        push_message!(session, tm)
    end
    tool_msgs
end

"""
    recover_from_overflow!(e, cutter, session, cb; on_status, on_retry) -> Bool

True if `e` was a context overflow or an image-count limit AND the session was changed
enough that one resend is worth it (not a guarantee it now fits); false means the
caller must rethrow.

These are the 4xx errors worth handling: the request is unsendable as-is, but shrinking
the session makes it sendable. An image-count limit only needs the excess older images
released. Without a cutter the session is not owned (e.g. a speculative copy sharing
the real messages), so nothing is mutated.
For context overflow the error carries the provider's exact token
counts — the only place they exist on a failed call — so recovery is precise rather
than a guess. Without this a session that overflows can never recover: the cutter only
learns from SUCCESSFUL calls, so `should_cut` stays false and every retry resends the
same oversized payload.
"""
function recover_from_overflow!(e, cutter, session, cb; on_status=noop, on_retry=nothing)
    (cutter === nothing || is_interrupt(e)) && return false
    # Overflow is rejected before any content streams. If chunks DID arrive, the user
    # already saw output from this turn and a resend would duplicate it (and mix two
    # attempts in the extractor).
    isempty(cb) || return false
    excess = image_count_excess(e)
    if excess !== nothing
        release_older_media!(session; prefix="data:image/", need=excess) || return false
        _notify_retry(on_retry, "The request had more images than the model accepts; older images were released and the request is being resent.")
        return true
    end
    _is_context_overflow_error(e) || return false
    info = parse_context_overflow(sprint(showerror, e))
    real_tokens = info === nothing ? 0 : info.used
    limit = info === nothing ? get_effective_limit(cutter) : info.limit
    on_status("COMPACTING")
    # Nothing left to free ⇒ false: resending the same payload would just loop.
    shrunk = try force_shrink!(cutter, session, real_tokens, limit) finally on_status("WORKING") end
    shrunk || return false
    _notify_retry(on_retry, "The conversation outgrew the model's context window; it was compacted and the request is being resent.")
    true
end

"""
    recover_from_rejected_reasoning!(e, session, cb) -> Bool

True if the provider rejected replayed reasoning state and the session held some: it is
dropped (the readable `reasoning` text stays), so one resend is worth it. Nothing streamed
yet is required, as for overflow: such a rejection happens before any output.
"""
function recover_from_rejected_reasoning!(e, session, cb)
    (is_interrupt(e) || !isempty(cb) || !_is_reasoning_replay_error(e)) && return false
    dropped = false
    for (i, m) in pairs(session.messages)
        m.reasoning_items === nothing && continue
        # Replace, never mutate: a speculative session shares these Message objects with the real one.
        session.messages[i] = Message(; (f => getfield(m, f) for f in fieldnames(Message))...,
            reasoning_items=nothing, reasoning_model=nothing)
        dropped = true
    end
    dropped && @warn "Provider rejected replayed reasoning state; resending without it" error=first(sprint(showerror, e), 300)
    dropped
end

_notify_retry(on_retry, text; attempt=1, of=2, wait=0) = isnothing(on_retry) || try
    on_retry(attempt, of, wait, text)
catch ex
    @warn "on_retry callback failed" exception=(ex, catch_backtrace())
end

"""Cancel flag set and it is a stop, not a steer (io types without the flags never stop)."""
stop_requested(io) =
    hasproperty(io, :cancel_flag) && io.cancel_flag !== nothing && io.cancel_flag[] &&
    !(hasproperty(io, :steering) && io.steering[])

function work(agent::FluidAgent, session::AbstractString; kwargs...)
    conv_ctx = Session(; messages=[create_user_message(session)])
    work(agent, conv_ctx; kwargs...)
end
"""
Run an LLM interaction with tool execution.
"""
function work(agent::FluidAgent, session::Session; cache=nothing,
    quiet::Bool=false,
    highlight_enabled::Bool=true,
    process_enabled::Bool=true,
    on_done=noop,
    on_finish=noop,
    on_start=noop,
    on_status=noop,  # Called with status: "COMPACTING" during compaction, "WORKING" after
    on_drain_user_queue=noop,  # Called before each LLM call; pushes queued user messages directly into session. Returns true if messages were drained.
    on_admitted=noop,  # Called right before each LLM request dispatch, after all setup (sys-msg, tools, compaction, payload). Used to release a bounded-admission slot; must be idempotent.
    on_queue_empty=Returns(true),  # Called after no-tool-call response; returns true if queue is empty (break), false if messages pending (continue loop).
    stop_after_tools=Returns(false),  # Called with Vector{ToolMessage} right after a native tool turn commits; true ends the loop cleanly (completed=true).
    on_steer=Returns(false),  # Called when the LLM stream was interrupted or returned tool calls; true = a STEER is pending (answer the queue now): what streamed is kept, pending tool calls are recorded as not run, and the loop goes on to drain. false = a real stop (rethrow) / nothing pending.
    on_meta_ai=noop,  # Called with (tokens, cost, elapsed) after each LLM response
    on_ai_message=noop,  # Called with each finished LLM response's assistant message (id = io.message_id), before it joins the session. Used to persist its provider reasoning state.
    on_images=noop,  # Called with Vector{String} of data URLs when the model itself generated images (e.g. Codex image_generation, Gemini image models)
    io=stdout,
    tool_kwargs=Dict(),
    thinking::Union{Nothing,Int}=nothing,
    MAX_ITERATIONS=500,
    cutter::Union{AbstractCutter, Nothing}=nothing,  # Optional cutter for mid-session compaction
    capacity_cooldown::Bool=false,
    on_capacity_error::Function=(_e, _model) -> nothing,  # Capacity, route-unavailable or quota-exhausted error: return authorized replacement or nothing; before any streamed chunk only.
    on_retry=nothing,  # Called with (attempt, max_retries, sleep_time, error_msg) on transient LLM errors
    rethrow_on_interrupt::Bool=true,  # If false, return partial content instead of rethrowing on interrupt
    tool_choice::String="auto",  # "none" forbids tool calls but INVALIDATES the message-level prompt cache (Anthropic docs: "changes to tool_choice ... affect message blocks"). For cache-riding throwaway inferences keep "auto" and set drop_tool_calls=true instead.
    drop_tool_calls::Bool=false,  # Discard returned tool_calls unexecuted (dropped from session; response object untouched). Unlike tool_choice="none", does NOT alter the outbound request — for read-only inferences that must preserve the cached prefix.
    prefix_messages::Function=Returns(AbstractMessage[]),  # () -> request-only messages after the system prompt (pinned reference docs); re-evaluated per LLM call, never stored in the session
    midstream::Symbol=:resend,  # Stream dropped mid-reply: :continue (keep partial, nudge) or :resend. See MIDSTREAM_NUDGE.
    on_refusal::Function=(_e, _model) -> nothing,  # ModelRefusalError: return the model to redo this step on, or nothing to rethrow.
    )
    model_kwargs(model) = apply_thinking_kwargs(get_api_kwargs_for_model(model, (; top_p=0.7)), get_model_name(model), thinking)
    api_kwargs = model_kwargs(agent.model)

    StreamCallbackTYPE = pickStreamCallbackforIO(io)
    response = nothing
    extractor = nothing  # Declare here so it's accessible in catch block
    i = 0
    capacity_switched = false  # At most one replacement per work invocation.
    completed = false  # Distinguish natural completion from iteration-limit exhaustion
    truncations = 0    # Responses cut off by the output-token limit with nothing to run
    resumes = 0        # Consecutive mid-stream drops resumed automatically
    committed = false  # The current extractor's text is already in the session

    try
        while i < MAX_ITERATIONS
            i += 1

            # A stop that landed while the tools ran: end the turn here instead of
            # spending an LLM call to discover it on the first streamed chunk.
            # A steer is not a stop — the drain below answers it.
            stop_requested(io) && throw(InterruptException())

            # Drain any queued user messages before LLM call
            on_drain_user_queue()

            # A request must never end with an assistant message: providers treat it
            # as prefill and newer models reject it (400). Reached when on_queue_empty
            # said "pending" but the drain added nothing to answer: stop drained the
            # channel concurrently, the payload carried no user content, or it only
            # re-delivered a tool_result that was already in the session.
            if !isempty(session.messages) && session.messages[end].role == :assistant
                completed = true
                break
            end

            # Re-initialize the system message after drain: a drain may invalidate it
            # (content = "") when settings/devices changed (e.g. rotated CDP token).
            # No-op when content is already built.
            sys_msg_content = initialize!(agent.sys_msg, agent)
            agent.sysmsg_patch === nothing || (sys_msg_content = agent.sysmsg_patch(sys_msg_content))

            # Recompute native tools after drain (tools may be populated/updated by drain)
            native_tools = get_native_tools(agent)
            # The drain or on_refusal may have switched agent.model: the request kwargs
            # must follow the model actually called.
            api_kwargs = model_kwargs(agent.model)

            # Check if compaction is needed before LLM call
            if cutter !== nothing && should_cut(cutter, session)
                on_status("COMPACTING")
                do_cut!(cutter, session)
                on_status("WORKING")
            end

            pt_messages = to_PT_messages(session, sys_msg_content; prefix=prefix_messages())

            # ── Shared: extractor, streaming callback, LLM call ──
            extractor = agent.extractor_type(agent.tools)
            committed = false
            extractor_fn(text) = extract_tool_calls(text, extractor, io; kwargs=tool_kwargs)

            cb = create(StreamCallbackTYPE(;
                io, on_start, highlight_enabled, process_enabled, quiet,
                on_meta_ai,
                on_done = () -> begin
                    process_enabled && extract_tool_calls("", extractor, io; kwargs=tool_kwargs, is_flush=true)
                    on_done()
                end,
                on_content = process_enabled ? extractor_fn : noop,
            ))
            # Setup for this iteration is done — the request that follows is I/O-bound.
            on_admitted()

            generate(messages) = aigenerate_with_config(agent.model, messages;
                cache, api_kwargs, streamcallback=cb, verbose=false, tools=native_tools, tool_choice, on_retry, capacity_cooldown)

            rebuilt() = to_PT_messages(session, sys_msg_content; prefix=prefix_messages())
            # One resend without replayed reasoning state if the provider rejects it; composes with
            # the recoveries below (each send gets it, and it cannot loop: nothing is left to drop).
            # `pt_messages` is rebound so a later capacity fallback resends the cleaned request.
            send(msgs) = try generate(msgs) catch e
                # Retrying without the deadline would silently start a new 24h budget.
                endswith(get_model_name(agent.model), "(persistent)") && rethrow()
                (!stop_requested(io) && recover_from_rejected_reasoning!(e, session, cb)) || rethrow()
                pt_messages = rebuilt()
                generate(pt_messages)
            end

            response = try
                try
                    send(pt_messages)
                catch e
                    e isa ModelRefusalError && rethrow()
                    if recover_from_overflow!(e, cutter, session, cb; on_status, on_retry)
                        pt_messages = rebuilt()
                        send(pt_messages)
                    else
                        # No output means no textual or native tool could have run.
                        # Preserve the exact messages and native tool schema; never rerun work().
                        (!capacity_switched && isempty(cb) && !stop_requested(io) && (_is_capacity_fallback_error(e) || _is_route_unavailable_error(e) || _is_quota_exhausted_error(e))) || rethrow(e)
                        replacement = on_capacity_error(e, agent.model)
                        replacement === nothing && rethrow(e)
                        stop_requested(io) && throw(InterruptException())
                        capacity_switched = true
                        agent.model = replacement
                        api_kwargs = model_kwargs(replacement)
                        send(pt_messages)  # Failure here propagates; no fallback recursion.
                    end
                end
            catch e
                if is_midstream_drop(e, cb)
                    # A Stop racing the drop is a cancel (outer catch flushes + saves).
                    stop_requested(io) && throw(InterruptException())
                    # The dead stream never fires on_done: close its open block.
                    process_enabled && extract_tool_calls("", extractor, io; kwargs=tool_kwargs, is_flush=true)
                    partial = hasproperty(extractor, :full_content) ? extractor.full_content : ""
                    committed = true  # handled here; a later interrupt must not save it again
                    # Keep what the user saw (also on the final failure, so a manual
                    # Continue resumes from it). :resend callers start over instead.
                    kept = midstream == :continue && !isempty(strip(partial))
                    if kept
                        ai_msg = create_AI_message(partial * "\n[cut off: connection dropped]")
                        hasproperty(io, :message_id) && (ai_msg.id = io.message_id)
                        push_message!(session, ai_msg)
                    end
                    stop_requested(io) && throw(InterruptException())
                    resumes < MAX_MIDSTREAM_RESUMES || throw(StreamDroppedError(e, resumes))
                    resumes += 1
                    @warn "LLM stream dropped mid-reply, retrying ($resumes/$MAX_MIDSTREAM_RESUMES, $midstream)" exception=(e, catch_backtrace())
                    kept && push_message!(session, create_user_message(MIDSTREAM_NUDGE))  # else: plain resend
                    wait = 2^resumes
                    _notify_retry(on_retry, "The connection to the model dropped mid-reply. Continuing automatically."; attempt=resumes, of=MAX_MIDSTREAM_RESUMES, wait)
                    hasproperty(io, :message_id) && (io.message_id = string(uuid4()))
                    i -= 1  # a retry of the same step, not a new one (MAX_ITERATIONS=1 callers too)
                    # Backoff that a Stop or steer cuts short: the loop top handles both.
                    deadline = time() + wait
                    while time() < deadline && !stop_requested(io) && !on_steer()
                        sleep(0.1)
                    end
                    continue
                end
                # The retry after a drop failed before streaming anything (its own HTTP
                # retries exhausted): still the same unstable connection, not a new error.
                resumes > 0 && !is_interrupt(e) && !(e isa ModelRefusalError) &&
                    _is_transient_error(e) && !_is_stall_error(e) && throw(StreamDroppedError(e, resumes))
                if e isa ModelRefusalError
                    # Don't replay a partial answer: text may already have executed tools.
                    has_partial_answer(cb) && rethrow()
                    # No reply to replay. Retry this same step on the caller's replacement.
                    replacement = on_refusal(e, agent.model)
                    replacement === nothing && rethrow(e)
                    agent.model = replacement
                    continue
                end
                is_interrupt(e) && on_steer() || rethrow(e)
                # Steer: the user wants a queued message answered NOW. Keep what
                # streamed (closed as a block, saved as a cut-off assistant message
                # so the model knows it was interrupted) and loop back to the drain.
                process_enabled && !isnothing(extractor) && extract_tool_calls("", extractor, io; kwargs=tool_kwargs, is_flush=true)
                partial = hasproperty(extractor, :full_content) ? extractor.full_content : ""
                if !isempty(strip(partial))
                    ai_msg = create_AI_message(partial * "\n[cut off here: the user sent a new message]")
                    hasproperty(io, :message_id) && (ai_msg.id = io.message_id)
                    push_message!(session, ai_msg)
                end
                hasproperty(io, :message_id) && (io.message_id = string(uuid4()))
                continue
            end

            resumes = 0
            response.finish_reason == "reasoning_deadline_exceeded" &&
                error("Persistent reasoning reached its 24-hour deadline. Send a new message to continue.")
            # ── Post-response handling (native API tool calling) ──
            # Hard read-only boundary: with tool_choice="none" (provider might still return
            # tool_calls) or drop_tool_calls=true (cache-safe throwaway inference), NEVER
            # execute them. Drop them and treat the response as plain text.
            tool_calls = (tool_choice == "none" || drop_tool_calls) ? nothing : response.tool_calls
            images = hasproperty(response, :image_data) ? response.image_data : nothing
            has_images = images !== nothing && !isempty(images)
            has_images && on_images(images)
            # Image-only reply: leave a trace in history so the model knows it answered.
            content = has_images && isempty(strip(response.content)) ?
                "[generated $(length(images)) image(s)]" : response.content
            ai_msg = create_AI_message(content; tool_calls, response.reasoning, response.reasoning_items, response.reasoning_model)
            hasproperty(io, :message_id) && (ai_msg.id = io.message_id)
            on_ai_message(ai_msg)

            # No tool calls → persist the assistant response immediately.
            if tool_calls === nothing || isempty(tool_calls)
                # Output-token limit hit with no tool call (typically one endless thinking
                # block): not a finished turn. Say so and go on, a bounded number of times,
                # instead of ending silently with nothing done.
                if tool_choice != "none" && !drop_tool_calls && response.finish_reason in TRUNCATED_FINISH_REASONS
                    isempty(strip(ai_msg.content)) && (ai_msg.content = "[cut off: output-token limit reached]")
                    push_message!(session, ai_msg)
                    truncations < MAX_TRUNCATIONS || error("The model hit its output-token limit $(truncations + 1) times in a row without calling a tool, so this turn was stopped unfinished. Send a message to continue, ideally asking for smaller steps.")
                    truncations += 1
                    push_message!(session, create_user_message(TRUNCATION_NUDGE))
                    hasproperty(io, :message_id) && (io.message_id = string(uuid4()))
                    continue
                end
                push_message!(session, ai_msg)
                if on_queue_empty()
                    completed = true
                    break
                else
                    # new assistant message is needed so we don't break
                end
            elseif on_steer()
                # Steer landed while the tool calls streamed: the response is whole
                # but the user wants the queue answered first. Don't start the tools;
                # record the calls with a not-run result so the session stays valid
                # and the model can re-issue them once it has read the new message.
                push_message!(session, ai_msg)
                for tc in tool_calls
                    push_message!(session, ToolMessage(content="[not run: the user sent a new message before this tool call started]", tool_call_id=tc["id"]))
                end
            else
                truncations = 0  # a tool call is progress: the limit counts truncations in a row
                process_native_tool_calls!(extractor, tool_calls, io; kwargs=tool_kwargs)

                # Approval continuations need the tool_use persisted before pausing.
                # A steer that lands here is NOT honoured: the turn is paused on the
                # user's own decision, the queue stays intact and is drained when the
                # approval resumes the turn. The runner resets the steer flags on exit.
                if any_tool_needs_approval(extractor)
                    push_message!(session, ai_msg)
                    completed = true
                    break
                end

                # Commit a native tool turn atomically. If collection is interrupted
                # or fails, the session must not retain tool_use entries without results.
                tool_msgs = commit_native_tool_turn!(session, ai_msg) do
                    collect_tool_messages(extractor; io)
                end
                if stop_after_tools(tool_msgs)
                    completed = true
                    break
                end
            end

            # Next iteration's assistant message ID
            hasproperty(io, :message_id) && (io.message_id = string(uuid4()))
        end
        if i >= MAX_ITERATIONS && !completed
            @warn "Agent reached maximum unsupervised iteration limit ($MAX_ITERATIONS). Contact dev@todofor.ai to increase."
            push_message!(session, create_user_message_with_vectors("[SYSTEM] Agent reached the maximum number of unsupervised iterations ($MAX_ITERATIONS). Send a new message to continue the conversation. If you need a higher autonomous limit, please contact dev@todofor.ai"))
        end
    catch e
        if is_interrupt(e)
            @info "Interrupt caught in work()" exception_type=typeof(e) has_extractor=!isnothing(extractor)
            # Close any open streaming block: the aborted stream never fires on_done,
            # so without this the frontend keeps a dangling "Thinking"/streaming block
            # (generationCompleted stays false, persisted in the DB too).
            if process_enabled && !isnothing(extractor)
                try
                    extract_tool_calls("", extractor, io; kwargs=tool_kwargs, is_flush=true)
                catch flush_err
                    @warn "Failed to flush open block on interrupt" exception=flush_err
                end
            end
            save_interrupted_content!(session, committed ? nothing : extractor)
            on_finish()
            if rethrow_on_interrupt
                rethrow(e)
            else
                partial = isnothing(extractor) || !hasproperty(extractor, :full_content) ? "" : extractor.full_content
                return isempty(strip(partial)) ? response : (content=partial * "\n[interrupted]", tool_calls=nothing)
            end
        else
            rethrow(e)
        end
    end

    on_finish()

    return response
end
