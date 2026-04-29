%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Aggregates an exportable RO-Crate JSON-LD document for a shared
%%% file/directory tree. Per-file/per-folder fragments are stored as
%%% JSON xattrs (?JSON_METADATA_KEY) and merged into a single crate.
%%%
%%% Supported fragment shapes per file/folder:
%%%
%%%   * single JSON-LD node (the file/folder *is* this node), e.g.
%%%
%%%       {"@id": "https://...cars.json", "@type": "File",
%%%        "name": "cars.json", "encodingFormat": "application/json"}
%%%
%%%   * full crate-like document `{"@graph": [...], "@context": ...}'
%%%     containing a metadata descriptor and the dataset itself
%%%     (the dataset is identified via descriptor.about), e.g. the
%%%     root folder fragment;
%%%
%%%   * flat list of nodes (a Dataset accompanied by Organizations,
%%%     DataDownloads, etc.) — the "primary" node is the one the
%%%     file/folder represents (Dataset/File/CreativeWork picked
%%%     heuristically), the rest is added to the graph as-is.
%%%
%%% Aggregation rules:
%%%
%%%   * traversal: DFS over the share starting at RootFileGuid;
%%%     each filesystem node is visited once (visited-by-guid set);
%%%   * accumulator: map keyed by node `@id', so the same JSON-LD
%%%     entity referenced from multiple files (e.g. a publisher
%%%     Organization) is included only once (visited-by-id set);
%%%   * the per-file primary node @id is what the parent folder's
%%%     `hasPart' refers to — user-defined @ids (URLs) are honoured;
%%%   * `hasPart' is auto-populated only when the user did not
%%%     supply one for that folder (so distribution-only datasets
%%%     are kept intact);
%%%   * a missing per-file fragment falls back to a synthetic node
%%%     built from file attributes (analogous to the JSON-LD content
%%%     manifest fallback);
%%%   * a missing root fragment falls back to the detached RO-Crate
%%%     cached on the corresponding od_handle (synced from Onezone
%%%     via Graph Sync; see od_handle.detached_ro_crate).
%%%
%%% The output `@context' / metadata descriptor are always emitted
%%% by this module; any descriptor inside a user fragment is
%%% discarded (its `about.@id' is still used to identify the
%%% fragment's primary node).
%%% @end
%%%-------------------------------------------------------------------
-module(ro_crate_assembler).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/datastore/datastore_models.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/fslogic/metadata.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include_lib("ctool/include/logging.hrl").

-export([
    export_ro_crate/3
]).

-define(RO_CRATE_CONTEXT, [
    <<"https://w3id.org/ro/crate/1.2/context">>,
    #{<<"prov">> => <<"http://www.w3.org/ns/prov#">>}
]).
-define(RO_CRATE_CONFORMS_TO, <<"https://w3id.org/ro/crate/1.2">>).
-define(METADATA_DESCRIPTOR_ID, <<"ro-crate-metadata.json">>).

%% Single-shot listing of all children of a directory.
-define(MAX_CHILDREN_LISTING, 16#FFFFFFFF).

%% Internal accumulator carried through the DFS.
%%   nodes        : #{NodeId :: binary() => Node :: map()}
%%   visited_guid : sets:set(file_id:file_guid())
%%   guid_to_id   : #{file_id:file_guid() => binary()}
%%                  caches the canonical (rewritten) primary @id
%%                  per file/folder so revisits return the same id
%%   user_supplied: sets:set(NodeId :: binary())
%%                  ids of nodes whose payload came from the user
%%                  (vs. synthesized fallback) - used to decide
%%                  whether `hasPart' may be auto-populated
%%   session      : session:id()
%%   oz_data_prefix : <OzUrl>/api/v3/onezone/shares/data/
-type state() :: #{
    nodes := #{binary() => map()},
    visited_guid := sets:set(file_id:file_guid()),
    guid_to_id := #{file_id:file_guid() => binary()},
    user_supplied := sets:set(binary()),
    session := session:id(),
    oz_data_prefix := binary()
}.


%%%===================================================================
%%% API
%%%===================================================================

-spec export_ro_crate(session:id(), file_id:file_guid(),
    od_handle:id() | undefined) -> json_utils:json_map().
export_ro_crate(SessionId, RootFileGuid, HandleId) ->
    {ok, RootAttr} = ?lfm_check(lfm:stat(SessionId, ?FILE_REF(RootFileGuid),
        [guid, name, type, size, mtime, creation_time])),
    OzUrl = oneprovider:get_oz_url(),
    OzDataPrefix = <<OzUrl/binary, "/api/v3/onezone/shares/data/">>,
    State0 = #{
        nodes => #{}, visited_guid => sets:new(),
        guid_to_id => #{},
        user_supplied => sets:new(), session => SessionId,
        oz_data_prefix => OzDataPrefix
    },
    %% Each file/folder gets a canonical, OZ-routed `@id' computed
    %% from its objectid: `<OzData>/<ObjectId>' for Dataset entities
    %% (folders/datasets are not directly downloadable), or
    %% `<OzData>/<ObjectId>/content' for File / DataDownload 
    {RootPrimaryId0, State1} = traverse(RootAttr, State0),

    %% Root-level fallback: if nothing user-supplied was found at the
    %% dataset root, replace it with the detached RO-Crate cached on
    %% the handle (synchronized from Onezone via Graph Sync).
    {RootPrimaryId, FinalState} =
        case sets:is_element(RootPrimaryId0, maps:get(user_supplied, State1)) of
            true ->
                {RootPrimaryId0, State1};
            false ->
                apply_handle_fallback(HandleId, RootPrimaryId0, State1)
        end,

    Nodes = maps:get(nodes, FinalState),

    %% Build final @graph: descriptor + root + remaining nodes
    %% (deduplicated by @id).
    Descriptor = build_metadata_descriptor(RootPrimaryId),
    RootNode = maps:get(RootPrimaryId, Nodes,
        default_root_node(RootPrimaryId, RootAttr)),
    OtherNodes = maps:values(maps:remove(RootPrimaryId, Nodes)),
    Graph = [Descriptor, RootNode | OtherNodes],

    #{
        <<"@context">> => ?RO_CRATE_CONTEXT,
        <<"@graph">>   => Graph
    }.


%%%===================================================================
%%% Internal - traversal
%%%===================================================================

%% @private
%% @doc DFS step. Returns the (rewritten) `@id' that represents this
%% file/folder — the parent's `hasPart' auto-fill uses it.
-spec traverse(#file_attr{}, state()) -> {binary(), state()}.
traverse(#file_attr{guid = Guid} = Attr,
         #{visited_guid := V, guid_to_id := G2I} = State) ->
    case sets:is_element(Guid, V) of
        true ->
            {maps:get(Guid, G2I), State};
        false ->
            State1 = State#{visited_guid => sets:add_element(Guid, V)},
            UserFragment = read_user_fragment(maps:get(session, State1), Guid),
            {PrimaryId, State2} = ingest_fragment(Attr, UserFragment, State1),
            State3 = State2#{guid_to_id =>
                (maps:get(guid_to_id, State2))#{Guid => PrimaryId}},
            State4 = recurse_children(Attr, PrimaryId, State3),
            {PrimaryId, State4}
    end.


%% @private
-spec recurse_children(#file_attr{}, binary(), state()) -> state().
recurse_children(#file_attr{type = ?DIRECTORY_TYPE, guid = DirGuid},
                 ParentPrimaryId, #{session := SessionId} = State) ->
    {ok, Children, _Token} = ?lfm_check(lfm:get_children_attrs(
        SessionId, ?FILE_REF(DirGuid),
        #{offset => 0, limit => ?MAX_CHILDREN_LISTING,
          tune_for_large_continuous_listing => false},
        [guid, name, type, size, mtime, creation_time]
    )),
    {ChildIds, StateAfterChildren} = lists:foldl(
        fun(#file_attr{type = T} = ChildAttr, {Acc, SAcc})
              when T =:= ?DIRECTORY_TYPE; T =:= ?REGULAR_FILE_TYPE ->
                {ChildPrimary, SAcc2} = traverse(ChildAttr, SAcc),
                {[ChildPrimary | Acc], SAcc2};
           (_, AccPair) ->
                AccPair
        end, {[], State}, Children),
    maybe_auto_fill_has_part(ParentPrimaryId, lists:reverse(ChildIds),
        StateAfterChildren);
recurse_children(_NonDir, _PrimaryId, State) ->
    State.


%%%===================================================================
%%% Internal - fragment ingestion
%%%===================================================================

%% @private
%% @doc Reads the JSON xattr fragment. Returns:
%%   * `none' if no fragment / unreadable / empty,
%%   * `{single, Map}',
%%   * `{graph, [Map, ...]}' (for both `@graph' and bare lists).
-spec read_user_fragment(session:id(), file_id:file_guid()) ->
    none | {single, map()} | {graph, [map()]}.
read_user_fragment(SessionId, FileGuid) ->
    try
        Value = mi_file_metadata:get_custom_metadata(
            SessionId, ?FILE_REF(FileGuid), json, [], false
        ),
        normalize_fragment(Value)
    catch
        _:_ -> none
    end.


%% @private
-spec normalize_fragment(term()) -> none | {single, map()} | {graph, [map()]}.
normalize_fragment(#{<<"@graph">> := Graph}) when is_list(Graph) ->
    case [N || N <- Graph, is_map(N)] of
        [] -> none;
        Ns -> {graph, Ns}
    end;
normalize_fragment(List) when is_list(List) ->
    case [N || N <- List, is_map(N)] of
        [] -> none;
        Ns -> {graph, Ns}
    end;
normalize_fragment(Map) when is_map(Map), map_size(Map) > 0 ->
    {single, Map};
normalize_fragment(_) ->
    none.


%% @private
%% @doc Decides which canonical `@id' represents this file/folder,
%% rewrites the fragment's primary node and all references to it,
%% and inserts the result into the accumulator.
%%
%% Rewriting rules (per fragment):
%%   * Primary entity (Dataset / File / CreativeWork) gets the
%%     OZ-routed `@id': `<OzData>/<ObjectId>' for Datasets,
%%     `.../content' otherwise.
%%   * Every additional `File' / `DataDownload'
%%     in the fragment also gets the OZ-routed `<.../content>' as
%%     its `@id' — they describe the same physical file at the
%%     download level. Their original (external) `@id' is recorded
%%     as `prov:wasDerivedFrom' for traceability.
%%   * `contentUrl' and `identifier' are stripped from any rewritten
%%     node; for `DataDownload' nodes `contentUrl' is then re-set to
%%     the new (downloadable) `@id' — the only entity type where
%%     `contentUrl' carries useful information.
%%   * All references of the form `{"@id": Old, ...}' (including
%%     deeply nested ones, e.g. `distribution.@id') are rewritten
%%     within the fragment based on the rename map above.
%%   * Other entities (`Organization', `Person', `CreativeWork'
%%     license, etc.) are kept verbatim and merged across fragments
%%     by `@id' (see `upsert_node/3').
-spec ingest_fragment(#file_attr{},
    none | {single, map()} | {graph, [map()]}, state()) ->
    {binary(), state()}.
ingest_fragment(Attr, none, State) ->
    %% No user fragment — fallback synthesises the primary node from
    %% raw file attributes; type is decided from the filesystem.
    NewId = canonical_id_for_attr(Attr, State),
    Fallback = build_fallback_node(NewId, Attr),
    {NewId, upsert_node(NewId, Fallback, State)};

ingest_fragment(Attr, {single, Node}, State) ->
    Type = type_of(Node),
    OldId = maps:get(<<"@id">>, Node, undefined),
    NewId = canonical_id(Attr, Type, State),
    Rewritten = finalize_rewritten_node(Node, OldId, NewId, Type),
    {NewId, upsert_user_node(NewId, Rewritten, State)};

ingest_fragment(Attr, {graph, Nodes}, State0) ->
    %% Drop the metadata descriptor (we always emit our own); learn
    %% the primary id from descriptor.about if present.
    {DescriptorAbout, NonDescriptorNodes} = extract_descriptor_about(Nodes),
    OldPrimaryId = pick_primary_id(DescriptorAbout, NonDescriptorNodes,
        undefined),
    PrimaryNode = find_node_by_id(NonDescriptorNodes, OldPrimaryId),
    PrimaryType = case PrimaryNode of
        undefined -> undefined;
        N -> type_of(N)
    end,
    NewPrimaryId = canonical_id(Attr, PrimaryType, State0),
    %% All downloadable entities (DataDownload / File)
    %% within the fragment share the same physical bytes — the
    %% file's `<.../content>' URL.
    DownloadableNewId = canonical_id(Attr, <<"DataDownload">>, State0),
    Rename = build_rename_map(NonDescriptorNodes, OldPrimaryId,
        NewPrimaryId, DownloadableNewId),
    State1 = lists:foldl(
        fun(N, S) ->
            ingest_graph_node(N, Rename, S)
        end, State0, NonDescriptorNodes),
    %% Ensure the primary node exists even if it was not in the list
    %% (e.g. only the descriptor + Organizations were present).
    State2 = case maps:is_key(NewPrimaryId, maps:get(nodes, State1)) of
        true -> State1;
        false -> upsert_user_node(NewPrimaryId,
            #{<<"@id">> => NewPrimaryId}, State1)
    end,
    {NewPrimaryId, State2}.


%% @private
%% @doc Builds `OldId => NewId' map covering the primary entity and
%% all downloadable entities (DataDownload / File)
%% found in the fragment. Anonymous nodes (no `@id') and the primary
%% node itself are handled by the caller.
-spec build_rename_map([map()], binary() | undefined, binary(), binary()) ->
    #{binary() => binary()}.
build_rename_map(Nodes, OldPrimaryId, NewPrimaryId, DownloadableNewId) ->
    Init = case OldPrimaryId of
        undefined -> #{};
        _ -> #{OldPrimaryId => NewPrimaryId}
    end,
    lists:foldl(
        fun(Node, Acc) ->
            case maps:get(<<"@id">>, Node, undefined) of
                undefined -> Acc;
                Id when Id =:= OldPrimaryId -> Acc;
                Id ->
                    case is_downloadable_type(type_of(Node)) of
                        true -> Acc#{Id => DownloadableNewId};
                        false -> Acc
                    end
            end
        end, Init, Nodes).


%% @private
%% @doc Inserts a single node from a graph fragment into the
%% accumulator, applying both the @id-rewrite (if the node is in
%% the rename map) and a deep rewrite of every nested reference
%% (e.g. `distribution.@id', `publisher.@id', …).
-spec ingest_graph_node(map(), #{binary() => binary()}, state()) -> state().
ingest_graph_node(Node, Rename, State) ->
    case maps:get(<<"@id">>, Node, undefined) of
        undefined ->
            %% Anonymous node — cannot be deduplicated nor referenced.
            State;
        OldId ->
            %% First rewrite all internal references via the rename map
            %% (distribution.@id, publisher.@id, etc.). Skip the node's
            %% own `@id' here — finalize_rewritten_node sets it.
            BodyRewritten = rewrite_references_with_map(
                maps:remove(<<"@id">>, Node), Rename),
            Type = type_of(Node),
            NewId = maps:get(OldId, Rename, OldId),
            Final = finalize_rewritten_node(
                BodyRewritten#{<<"@id">> => OldId}, OldId, NewId, Type),
            upsert_user_node(NewId, Final, State)
    end.


%% @private
%% @doc Sets `@id' to NewId, drops `contentUrl' and `identifier'.
%% When the id actually changes, records `prov:wasDerivedFrom' with
%% the original id so the rewrite is traceable. For DataDownload
%% entities, `contentUrl' is re-set to the new (downloadable) `@id'
%% — the only place the field carries actionable info now that the
%% id is itself dereferenceable.
-spec finalize_rewritten_node(map(), binary() | undefined, binary(), term()) ->
    map().
finalize_rewritten_node(Node, OldId, NewId, Type) ->
    Stripped = maps:without([<<"contentUrl">>, <<"identifier">>],
        Node#{<<"@id">> => NewId}),
    WithProv = case OldId of
        undefined -> Stripped;
        NewId -> Stripped;
        _ -> Stripped#{<<"prov:wasDerivedFrom">> => #{<<"@id">> => OldId}}
    end,
    case is_data_download_type(Type) of
        true  -> WithProv#{<<"contentUrl">> => NewId};
        false -> WithProv
    end.


%% @private
-spec is_downloadable_type(term()) -> boolean().
is_downloadable_type(undefined) -> false;
is_downloadable_type(T) when is_binary(T) ->
    lists:member(T, [<<"File">>, <<"DataDownload">>]);
is_downloadable_type(L) when is_list(L) ->
    lists:any(fun is_downloadable_type/1, L);
is_downloadable_type(_) -> false.

%% @private
-spec is_data_download_type(term()) -> boolean().
is_data_download_type(undefined) -> false;
is_data_download_type(T) when is_binary(T) -> T =:= <<"DataDownload">>;
is_data_download_type(L) when is_list(L) -> lists:member(<<"DataDownload">>, L);
is_data_download_type(_) -> false.


%% @private
%% @doc Returns the OZ-routed canonical `@id' for the file/folder,
%% choosing the `/content' suffix based on whether the entity is a
%% Dataset (no suffix) or a downloadable resource (with suffix).
-spec canonical_id(#file_attr{}, term(), state()) -> binary().
canonical_id(#file_attr{guid = Guid}, PrimaryType,
             #{oz_data_prefix := OzDataPrefix}) ->
    {ok, ObjectId} = file_id:guid_to_objectid(Guid),
    Base = <<OzDataPrefix/binary, ObjectId/binary>>,
    case is_dataset_type(PrimaryType) of
        true  -> Base;
        false -> <<Base/binary, "/content">>
    end.

%% @private
-spec canonical_id_for_attr(#file_attr{}, state()) -> binary().
canonical_id_for_attr(#file_attr{type = ?DIRECTORY_TYPE} = Attr, State) ->
    canonical_id(Attr, <<"Dataset">>, State);
canonical_id_for_attr(Attr, State) ->
    canonical_id(Attr, <<"File">>, State).

%% @private
-spec type_of(map()) -> term().
type_of(Node) -> maps:get(<<"@type">>, Node, undefined).

%% @private
-spec is_dataset_type(term()) -> boolean().
is_dataset_type(undefined) -> false;
is_dataset_type(T) when is_binary(T) -> T =:= <<"Dataset">>;
is_dataset_type(Ts) when is_list(Ts) -> lists:member(<<"Dataset">>, Ts);
is_dataset_type(_) -> false.

%% @private
-spec find_node_by_id([map()], binary() | undefined) -> map() | undefined.
find_node_by_id(_Nodes, undefined) -> undefined;
find_node_by_id([], _) -> undefined;
find_node_by_id([#{<<"@id">> := Id} = N | _], Id) -> N;
find_node_by_id([_ | Rest], Id) -> find_node_by_id(Rest, Id).

%% @private
%% @doc Deep-walk: replace every nested map's `@id' value found in
%% the rename map with the corresponding new id. All other fields
%% and values are preserved verbatim.
-spec rewrite_references_with_map(term(), #{binary() => binary()}) -> term().
rewrite_references_with_map(M, Rename) when is_map(M) ->
    M1 = case maps:get(<<"@id">>, M, undefined) of
             undefined -> M;
             Id ->
                 case maps:get(Id, Rename, undefined) of
                     undefined -> M;
                     NewId -> M#{<<"@id">> => NewId}
                 end
         end,
    maps:map(fun(_K, V) -> rewrite_references_with_map(V, Rename) end, M1);
rewrite_references_with_map(L, Rename) when is_list(L) ->
    [rewrite_references_with_map(E, Rename) || E <- L];
rewrite_references_with_map(Other, _Rename) ->
    Other.


%% @private
%% @doc Pulls out the metadata descriptor (if any) and returns
%% `{AboutId | undefined, RemainingNodes}'.
-spec extract_descriptor_about([map()]) -> {binary() | undefined, [map()]}.
extract_descriptor_about(Nodes) ->
    {DescriptorOpt, Rest} = lists:foldr(
        fun(N, {DescAcc, RestAcc}) ->
            case is_metadata_descriptor(N) of
                true  -> {N, RestAcc};
                false -> {DescAcc, [N | RestAcc]}
            end
        end, {undefined, []}, Nodes),
    AboutId = case DescriptorOpt of
        undefined -> undefined;
        Desc ->
            case maps:get(<<"about">>, Desc, undefined) of
                #{<<"@id">> := AId} -> AId;
                _ -> undefined
            end
    end,
    {AboutId, Rest}.


%% @private
-spec is_metadata_descriptor(map()) -> boolean().
is_metadata_descriptor(#{<<"@id">> := ?METADATA_DESCRIPTOR_ID}) ->
    true;
is_metadata_descriptor(#{<<"conformsTo">> := #{<<"@id">> := CT}})
    when CT =:= ?RO_CRATE_CONFORMS_TO ->
    true;
is_metadata_descriptor(_) ->
    false.


%% @private
%% @doc Picks the @id that represents this filesystem entity:
%%  1. descriptor.about.@id, if present;
%%  2. else first Dataset/File/CreativeWork node;
%%  3. else first node with an @id;
%%  4. else the supplied default (may be `undefined').
-spec pick_primary_id(binary() | undefined, [map()], binary() | undefined) ->
    binary() | undefined.
pick_primary_id(AboutId, _Nodes, _Default) when AboutId =/= undefined ->
    AboutId;
pick_primary_id(undefined, Nodes, Default) ->
    case first_node_of_type(Nodes, [<<"Dataset">>, <<"File">>, <<"CreativeWork">>]) of
        {ok, #{<<"@id">> := Id}} -> Id;
        _ ->
            case [Id || #{<<"@id">> := Id} <- Nodes] of
                [Id | _] -> Id;
                [] -> Default
            end
    end.


%% @private
-spec first_node_of_type([map()], [binary()]) -> {ok, map()} | none.
first_node_of_type([], _) -> none;
first_node_of_type([N | Rest], Types) ->
    case node_type_matches(N, Types) of
        true -> {ok, N};
        false -> first_node_of_type(Rest, Types)
    end.

-spec node_type_matches(map(), [binary()]) -> boolean().
node_type_matches(#{<<"@type">> := T}, Types) when is_binary(T) ->
    lists:member(T, Types);
node_type_matches(#{<<"@type">> := Ts}, Types) when is_list(Ts) ->
    lists:any(fun(T) -> lists:member(T, Types) end, Ts);
node_type_matches(_, _) ->
    false.


%%%===================================================================
%%% Internal - hasPart auto-fill
%%%===================================================================

%% @private
%% @doc Adds children's primary ids to the parent's `hasPart'. If the
%% parent already declares its own `hasPart' (e.g. from a user
%% fragment), the new ids are appended after the existing ones,
%% deduplicated by `@id' — we never drop user-declared entries.
-spec maybe_auto_fill_has_part(binary(), [binary()], state()) -> state().
maybe_auto_fill_has_part(_ParentId, [], State) ->
    State;
maybe_auto_fill_has_part(ParentId, ChildIds,
                         #{nodes := Nodes} = State) ->
    Parent = maps:get(ParentId, Nodes, #{<<"@id">> => ParentId}),
    Existing = case maps:get(<<"hasPart">>, Parent, undefined) of
                   undefined -> [];
                   L when is_list(L) -> L;
                   Single -> [Single]
               end,
    ExistingIds = [Id || #{<<"@id">> := Id} <- Existing],
    NewRefs = [#{<<"@id">> => Id} || Id <- ChildIds,
                                     not lists:member(Id, ExistingIds)],
    case NewRefs of
        [] -> State;
        _ ->
            Updated = Parent#{<<"hasPart">> => Existing ++ NewRefs},
            State#{nodes => Nodes#{ParentId => Updated}}
    end.


%%%===================================================================
%%% Internal - root-level handle fallback
%%%===================================================================

%% @private
%% @doc If the dataset root has no user-supplied metadata, replace
%% the synthetic root node with the dataset entity from the cached
%% detached RO-Crate (Graph-Sync replicated od_handle.detached_ro_crate).
%% Other entities from the detached crate are folded into the
%% accumulator (deduplicated by @id, never overriding existing
%% nodes that came from per-file fragments).
-spec apply_handle_fallback(od_handle:id() | undefined, binary(), state()) ->
    {binary(), state()}.
apply_handle_fallback(undefined, RootId, State) ->
    {RootId, State};
apply_handle_fallback(HandleId, RootId, State) ->
    case fetch_detached_ro_crate(HandleId) of
        none ->
            {RootId, State};
        {ok, Map} ->
            Nodes = case Map of
                #{<<"@graph">> := G} when is_list(G) ->
                    [N || N <- G, is_map(N)];
                _ -> []
            end,
            {AboutId, NonDesc} = extract_descriptor_about(Nodes),
            NewRootId = pick_primary_id(AboutId, NonDesc, RootId),
            CurrentNodes = maps:get(nodes, State),
            %% Capture children listing computed by the DFS for the
            %% synthetic root so it can be re-attached to the new
            %% (handle-derived) root entity.
            OldRootHasPart = case maps:find(RootId, CurrentNodes) of
                {ok, OldRoot} -> maps:get(<<"hasPart">>, OldRoot, undefined);
                error -> undefined
            end,
            %% Drop the synthetic root node first.
            CurrentNodes2 = maps:remove(RootId, CurrentNodes),
            State2 = State#{nodes => CurrentNodes2},
            %% Merge each entity from the detached crate, but never
            %% overwrite a node already present (per-file fragments
            %% from non-root paths win).
            State3 = lists:foldl(
                fun(#{<<"@id">> := Id} = N, S) ->
                        merge_if_absent(Id, N, S);
                   (_, S) -> S
                end, State2, NonDesc),
            %% Re-inject hasPart on the new root entity — the detached
            %% RO-Crate from oz-worker doesn't know our share's tree
            %% layout, so we surface it here. Never overwrite a
            %% hasPart already declared by the detached crate itself.
            State4 = inject_has_part_if_absent(NewRootId, OldRootHasPart, State3),
            {NewRootId, State4}
    end.


%% @private
%% @doc Re-attaches the synthetic root's `hasPart' (children of the
%% share's root folder) onto the new root entity coming from the
%% detached crate. If that entity already declares its own
%% `hasPart', the new ids are appended (deduplicated by `@id').
-spec inject_has_part_if_absent(binary(), undefined | term(), state()) -> state().
inject_has_part_if_absent(_NewRootId, undefined, State) ->
    State;
inject_has_part_if_absent(NewRootId, NewHasPart, #{nodes := Nodes} = State) ->
    Node = maps:get(NewRootId, Nodes, #{<<"@id">> => NewRootId}),
    Existing = case maps:get(<<"hasPart">>, Node, undefined) of
                   undefined -> [];
                   L when is_list(L) -> L;
                   Single -> [Single]
               end,
    ExistingIds = [Id || #{<<"@id">> := Id} <- Existing],
    NewRefs0 = case NewHasPart of
                   L2 when is_list(L2) -> L2;
                   Other -> [Other]
               end,
    NewRefs = [Ref || #{<<"@id">> := Id} = Ref <- NewRefs0,
                      not lists:member(Id, ExistingIds)],
    case NewRefs of
        [] -> State;
        _ ->
            Updated = Node#{<<"hasPart">> => Existing ++ NewRefs},
            State#{nodes => Nodes#{NewRootId => Updated}}
    end.


%% @private
-spec fetch_detached_ro_crate(od_handle:id()) -> none | {ok, map()}.
fetch_detached_ro_crate(HandleId) ->
    try
        case handle_logic:get_public_data(?GUEST_SESS_ID, HandleId) of
            {ok, #document{value = #od_handle{detached_ro_crate = Bin}}}
              when is_binary(Bin), Bin =/= <<>> ->
                case json_utils:decode(Bin) of
                    Map when is_map(Map) -> {ok, Map};
                    _ -> none
                end;
            _ ->
                none
        end
    catch _:_ ->
        none
    end.


%%%===================================================================
%%% Internal - node accumulator helpers
%%%===================================================================

%% @private
%% @doc Inserts a node into the accumulator, keyed by `@id'. When a
%% node with the same `@id' already exists (e.g. an Organization or
%% Person referenced from multiple per-file fragments), the two are
%% merged — fields of the FIRST-seen node win and only previously
%% missing keys from the new payload are added. Identical entities
%% therefore collapse into a single graph vertex with no data loss
%% even if subsequent fragments enrich the entity with extra fields.
-spec upsert_node(binary(), map(), state()) -> state().
upsert_node(Id, Node, #{nodes := Nodes} = State) ->
    Updated = case maps:find(Id, Nodes) of
        {ok, Existing} ->
            %% maps:merge(M1, M2) — keys from M2 win on conflict; we
            %% want existing to win, so put it on the right.
            maps:merge(Node, Existing);
        error -> Node
    end,
    State#{nodes => Nodes#{Id => Updated}}.


%% @private
%% @doc Like upsert_node/3 but also marks the id as "user-supplied".
-spec upsert_user_node(binary(), map(), state()) -> state().
upsert_user_node(Id, Node, #{user_supplied := US} = State) ->
    State1 = upsert_node(Id, Node, State),
    State1#{user_supplied => sets:add_element(Id, US)}.


%% @private
-spec merge_if_absent(binary(), map(), state()) -> state().
merge_if_absent(Id, Node, #{nodes := Nodes} = State) ->
    case maps:is_key(Id, Nodes) of
        true -> State;
        false -> State#{nodes => Nodes#{Id => Node}}
    end.


%%%===================================================================
%%% Internal - fallbacks & helpers
%%%===================================================================

%% @private
-spec build_metadata_descriptor(binary()) -> map().
build_metadata_descriptor(RootId) ->
    #{
        <<"@id">> => ?METADATA_DESCRIPTOR_ID,
        <<"@type">> => <<"CreativeWork">>,
        <<"conformsTo">> => #{<<"@id">> => ?RO_CRATE_CONFORMS_TO},
        <<"about">> => #{<<"@id">> => RootId}
    }.


%% @private
-spec default_root_node(binary(), #file_attr{}) -> map().
default_root_node(RootId, Attr) ->
    Node = build_fallback_node(RootId, Attr),
    Node#{<<"@type">> => <<"Dataset">>}.


%% @private
%% @doc Synthetic node from raw file attributes (used when no
%% user fragment is present for the file/folder).
-spec build_fallback_node(binary(), #file_attr{}) -> map().
build_fallback_node(NodeId, #file_attr{
    type = Type, name = Name, size = Size,
    mtime = MTime, creation_time = CreationTime
}) ->
    Base = #{
        <<"@id">> => NodeId,
        <<"@type">> => fallback_type(Type),
        <<"name">> => Name
    },
    Base1 = maybe_put(<<"contentSize">>, format_size(Size), Base),
    Base2 = maybe_put(<<"dateModified">>, format_timestamp(MTime), Base1),
    Base3 = maybe_put(<<"dateCreated">>, format_timestamp(CreationTime), Base2),
    case Type of
        ?REGULAR_FILE_TYPE ->
            {MimeT, MimeS, _} = cow_mimetypes:all(Name),
            Base3#{<<"encodingFormat">> => <<MimeT/binary, "/", MimeS/binary>>};
        _ ->
            Base3
    end.


%% @private
-spec fallback_type(onedata_file:type()) -> binary().
fallback_type(?DIRECTORY_TYPE)    -> <<"Dataset">>;
fallback_type(?REGULAR_FILE_TYPE) -> <<"File">>;
fallback_type(_)                  -> <<"CreativeWork">>.


%% @private
-spec maybe_put(binary(), term(), map()) -> map().
maybe_put(_K, undefined, M) -> M;
maybe_put(_K, null, M) -> M;
maybe_put(K, V, M) -> M#{K => V}.


%% @private
-spec format_timestamp(undefined | non_neg_integer()) -> undefined | binary().
format_timestamp(undefined) -> undefined;

format_timestamp(Ts) ->
    list_to_binary(calendar:system_time_to_rfc3339(Ts, [{unit, second}])).


%% @private
-spec format_size(undefined | non_neg_integer()) -> undefined | binary().
format_size(undefined) -> undefined;
format_size(Size) -> integer_to_binary(Size).
