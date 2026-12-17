# module CompilerExt

using .CC: SimpleVector, AbsIntState,
           MethodMatch, MethodInstance, InferenceResult, typeinf, result_is_constabi, codeinfo_for_const,
           OptimizationState, optimize, get_inference_world, specialize_method, CACHE_MODE_GLOBAL, is_stmt_inline,
           get_curr_ssaflag, code_cache, CodeInstance, may_optimize, is_inlineable, CACHE_MODE_LOCAL,
           return_cached_result, InferenceParams, add_remark!, Future, MethodCallResult, Effects, is_cached,
           frame_parent, resolve_call_cycle!, _time_ns, engine_reserve, engine_reject, typeinf_lattice, InferenceState,
           assign_parentchild!, update_valid_age!, adjust_effects, effects_for_cycle,
           refine_exception_type, add_cycle_backedge!
if VERSION >= v"1.14.0-DEV.60"
using .CC: ci_get_source, _schedule_edge_infer_task!, use_const_api
end
if VERSION >= v"1.14.0-DEV.2874" # julia commit 311f373e01
using .CC: materialize_inference_edges, lookup_cached_edge
end
if VERSION >= v"1.15.0-DEV.1125" # julia commit 069f9c7cb3
using .CC: lookup_limited_result
end

# from julia/Compiler/src/typeinfer.jl
import .CC: typeinf_edge
# compute (and cache) an inferred AST and return the current best estimate of the result type
function typeinf_edge(interp::FemtoInterpreter, method::Method, @nospecialize(atype), sparams::SimpleVector, caller::AbsIntState, edgecycle::Bool, edgelimited::Bool, edgerecursed::Bool)
    mi = specialize_method(method, atype, sparams)
    cache_mode = CACHE_MODE_GLOBAL # cache edge targets globally by default
    force_inline = is_stmt_inline(get_curr_ssaflag(caller))
    edge_ci = nothing
    cached, missing_source_edge = lookup_cached_edge(interp, method, mi, caller,
        force_inline, edgecycle, edgelimited, edgerecursed)
    if cached !== nothing
        return cached
    elseif missing_source_edge !== nothing
        # Reuse a sourceless result only when `mi` is already active in this
        # interpreter's inference cycle; otherwise local inference may recover source.
        if edgerecursed && find_call_cycle(interp, mi, caller) !== nothing
            return return_cached_result(interp, method, missing_source_edge, nothing, caller,
                edgecycle, edgelimited, edgerecursed)
        end
        # A globally published executable target exists, but its source was discarded.
        # Re-infer only the source/facts and certify that local work with a local proof.
        cache_mode = CACHE_MODE_LOCAL
        edge_ci = missing_source_edge
    end
    if !InferenceParams(interp).force_enable_inference && ccall(:jl_get_module_infer, Cint, (Any,), method.module) == 0
        add_remark!(interp, caller, "[typeinf_edge] Inference is disabled for the target module")
        return Future(MethodCallResult(interp, caller, method, Any, Any, Effects(), nothing, edgecycle, edgelimited, edgerecursed))
    end
    if !edgerecursed && !edgelimited
        # the callstack walk proved there is no cycle to resolve, as long as
        # `atype` was not coarsened to an on-stack specialization after that walk
        frame = false
    elseif !is_cached(caller) && frame_parent(caller) === nothing
        # this caller exists to return to the user
        # (if we asked resolve_call_cycle!, it might instead detect that there is a cycle that it can't merge)
        frame = false
    else
        frame = resolve_call_cycle!(interp, mi, caller)
    end
    if frame === false
        limited = lookup_limited_result(interp, caller, mi)
        if limited !== nothing
            return return_cached_result(interp, method, limited, edge_ci, caller,
                edgecycle, edgelimited, edgerecursed)
        end
        # completely new, but check again after reserving in the engine
        if cache_mode == CACHE_MODE_GLOBAL
            reserve_start = _time_ns() # subtract engine_reserve (thread-synchronization) time from callers to avoid double-counting
            ci_from_engine = engine_reserve(interp, mi)
            caller.time_paused += (_time_ns() - reserve_start)
            cached, missing_source_edge = lookup_cached_edge(interp, method, mi, caller,
                force_inline, edgecycle, edgelimited, edgerecursed)
            if cached !== nothing
                engine_reject(interp, ci_from_engine)
                return cached
            elseif missing_source_edge !== nothing
                engine_reject(interp, ci_from_engine)
                ci_from_engine = nothing
                cache_mode = CACHE_MODE_LOCAL
                edge_ci = missing_source_edge
            end
        else
            ci_from_engine = nothing
        end
        result = InferenceResult(mi, typeinf_lattice(interp))
        if ci_from_engine !== nothing
            result.ci = ci_from_engine
        elseif !iszero(cache_mode & CACHE_MODE_GLOBAL)
            result.ci = ccall(:jl_new_codeinst_uninit, Any, (Any, Any),
                mi, cache_owner(interp))::CodeInstance
        end
        frame = InferenceState(result, cache_mode, interp) # always use the cache for edge targets
        if frame === nothing
            add_remark!(interp, caller, "[typeinf_edge] Failed to retrieve source")
            # can't get the source for this, so we know nothing
            if ci_from_engine !== nothing
                engine_reject(interp, ci_from_engine)
            end
            return Future(MethodCallResult(interp, caller, method, Any, Any, Effects(), nothing, edgecycle, edgelimited, edgerecursed))
        end
        assign_parentchild!(frame, caller)
        # the actual inference task for this edge is going to be scheduled within `typeinf_local` via the callstack queue
        # while splitting off the rest of the work for this caller into a separate workq thunk
        return _schedule_edge_infer_task!(caller, frame, result, method, edge_ci, edgecycle, edgelimited, edgerecursed)
    elseif frame === true
        # unresolvable cycle
        add_remark!(interp, caller, "[typeinf_edge] Unresolvable cycle")
        return Future(MethodCallResult(interp, caller, method, Any, Any, Effects(), nothing, edgecycle, edgelimited, edgerecursed))
    end
    # return the current knowledge about this cycle
    frame = frame::InferenceState
    update_valid_age!(caller, get_inference_world(interp), frame.valid_worlds)
    effects = effects_for_cycle(frame, method)
    bestguess = frame.bestguess
    exc_bestguess = refine_exception_type(frame.exc_bestguess, effects)
    add_cycle_backedge!(caller, frame)
    result = frame.result
    edge = get(code_cache(interp), result.linfo, nothing)
    edge isa CodeInstance || (edge = nothing)
    if edge !== nothing
        update_valid_age!(caller, get_inference_world(interp), proof_worlds(edge))
    end
    return Future(MethodCallResult(interp, caller, method, bestguess, exc_bestguess, effects,
        edge, edgecycle, edgelimited, edgerecursed;
        force_edgecycle=false, needs_mi_edge=edge === nothing))
end # typeinf_edge

# from julia/Compiler/src/typeinfer.jl
if VERSION >= v"1.13.0-DEV.483" # julia commit 3864b18af6
using .CC: ir_to_codeinf!
import .CC: typeinf_frame
typeinf_frame(interp::FemtoInterpreter, match::MethodMatch, run_optimizer::Bool) =
    typeinf_frame(interp, specialize_method(match), run_optimizer)
typeinf_frame(interp::FemtoInterpreter, method::Method, @nospecialize(atype), sparams::SimpleVector,
              run_optimizer::Bool) =
    typeinf_frame(interp, specialize_method(method, atype, sparams), run_optimizer)
function typeinf_frame(interp::FemtoInterpreter, mi::MethodInstance, run_optimizer::Bool)
    result = InferenceResult(mi, typeinf_lattice(interp))
    frame = InferenceState(result, #=cache_mode=#:no, interp)
    frame === nothing && return nothing
    typeinf(interp, frame)
    is_inferred(frame) || return nothing
    if run_optimizer
        if result_is_constabi(interp, frame.result)
            rt = frame.result.result::Const
            edges = materialize_inference_edges(frame.edges)
            src = codeinfo_for_const(interp, frame.linfo, frame.valid_worlds, edges, rt.val)
        else
            opt = OptimizationState(frame, interp)
            optimize(interp, opt, frame.result)
            src = ir_to_codeinf!(opt, frame, materialize_inference_edges(opt.inlining.edges))
        end
        result.src = frame.src = src
    end
    return frame
end # function typeinf_frame
end # if VERSION >= v"1.13.0-DEV.483"

# module CompilerExt
