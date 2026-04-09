%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Converts an #imo_record{} to RO-Crate 1.2 JSON (ro-crate-metadata.json).
%%%
%%% Builds a flat JSON-LD @graph in phases:
%%%   1. Metadata descriptor (conformsTo RO-Crate 1.2)
%%%   2. Root Dataset:
%%%      - name, alternateName, description, datePublished (required)
%%%      - keywords, about (DefinedTerm refs), inLanguage
%%%      - creator, contributor, publisher (Person / Organization)
%%%      - license (hardcoded CC0), dcterms:rights (from IMO rights)
%%%      - spatialCoverage (text from spatial), dcterms:coverage
%%%      - temporalCoverage, material (@id refs for URIs),
%%%        dcterms:extent, encodingFormat, contentSize
%%%      - dateCreated, dateModified, isBasedOn (sources)
%%%      - isAccessibleForFree, conditionsOfAccess,
%%%        dcterms:accessRights (COAR DefinedTerm)
%%%      - prov:wasDerivedFrom (metadata crosswalk provenance)
%%%   3. Identifier entities (PropertyValue + cite-as URL)
%%%   4. Data entities (File / MediaObject -> hasPart)
%%%   5. Distribution entities (DataDownload -> distribution)
%%%   6. WebPage entities (-> subjectOf)
%%%   7. Relation entities (DataCite relationType -> schema.org, fallback dcterms:relation)
%%%   8. Funding entities (Grant + funder Organization)
%%%
%%% Extended @context includes dcterms and prov prefixes.
%%% Only attached mode is supported (root @id = "./").
%%% @end
%%%-------------------------------------------------------------------
-module(imo_to_ro_crate_metadata).
-author("Adam Bista").

-include("modules/fslogic/fslogic_common.hrl").
-include("modules/fslogic/imo.hrl").
-include_lib("ctool/include/logging.hrl").

-export([convert/1, convert/2]).

-define(RO_CRATE_VERSION, <<"1.2">>).
-define(RO_CRATE_CONTEXT, [<<"https://w3id.org/ro/crate/1.2/context">>,
    #{<<"dcterms">> => <<"http://purl.org/dc/terms/">>,
      <<"prov">> => <<"http://www.w3.org/ns/prov#">>}]).
-define(RO_CRATE_CONFORMSTO, <<"https://w3id.org/ro/crate/1.2">>).

%%%===================================================================
%%% Types
%%%===================================================================

-type convert_opts() :: #{
    crate_mode => attached,
    root_id => binary()
}.

-type graph_state() :: #{
    entities := #{binary() => json_utils:json_map()},
    counters := #{atom() => non_neg_integer()}
}.

%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc Converts an #imo_record{} to RO-Crate 1.2 JSON map (attached).
%%--------------------------------------------------------------------
-spec convert(#imo_record{}) -> json_utils:json_map().
convert(ImoRecord) ->
    convert(ImoRecord, #{}).

-spec convert(#imo_record{}, convert_opts()) -> json_utils:json_map().
convert(ImoRecord, Opts) ->
    RootId = maps:get(root_id, Opts, <<"./">>),

    State0 = new_state(),
    State1 = add_descriptor(State0, RootId),
    State2 = add_root_dataset(State1, ImoRecord, RootId),
    State3 = add_identifier_entities(State2, ImoRecord, RootId),
    State4 = add_data_entities(State3, ImoRecord, RootId),
    State5 = add_distribution_entities(State4, ImoRecord, RootId),
    State6 = add_webpage_entities(State5, ImoRecord, RootId),
    State7 = add_relation_entities(State6, ImoRecord, RootId),
    State8 = add_funding_entities(State7, ImoRecord, RootId),

    Entities = maps:get(entities, State8),
    Graph = maps:values(Entities),

    #{
        <<"@context">> => ?RO_CRATE_CONTEXT,
        <<"@graph">> => Graph
    }.


%%%===================================================================
%%% Internal - state management
%%%===================================================================

%% @private
-spec new_state() -> graph_state().
new_state() ->
    #{
        entities => #{},
        counters => #{
            person => 0, org => 0,
            file => 0,
            grant => 0, funder => 0, id => 0
        }
    }.

%% @private
-spec put_entity(graph_state(), binary(), json_utils:json_map()) -> graph_state().
put_entity(State, Id, Entity) ->
    Entities = maps:get(entities, State),
    State#{entities := Entities#{Id => Entity}}.

%% @private
-spec next_id(graph_state(), atom()) -> {binary(), graph_state()}.
next_id(State, Kind) ->
    Counters = maps:get(counters, State),
    N = maps:get(Kind, Counters, 0) + 1,
    Prefix = atom_to_binary(Kind, utf8),
    Id = <<"#", Prefix/binary, "-", (integer_to_binary(N))/binary>>,
    {Id, State#{counters := Counters#{Kind := N}}}.

%% @private Appends refs to a key on the root entity.
-spec append_to_root(graph_state(), binary(), binary(), [json_utils:json_map()]) ->
    graph_state().
append_to_root(State, _RootId, _Key, []) ->
    State;
append_to_root(State, RootId, Key, NewRefs) ->
    Entities = maps:get(entities, State),
    Root = maps:get(RootId, Entities),
    Existing = case maps:get(Key, Root, undefined) of
        undefined -> [];
        L when is_list(L) -> L;
        Single -> [Single]
    end,
    put_entity(State, RootId, Root#{Key => Existing ++ NewRefs}).

%% @private Sets a key on the root entity (replaces any previous value).
-spec set_on_root(graph_state(), binary(), binary(),
    undefined | [] | term()) -> graph_state().
set_on_root(State, _RootId, _Key, undefined) -> State;
set_on_root(State, _RootId, _Key, []) -> State;
set_on_root(State, RootId, Key, Value) ->
    Entities = maps:get(entities, State),
    Root = maps:get(RootId, Entities),
    put_entity(State, RootId, Root#{Key => Value}).


%%%===================================================================
%%% Phase 1 - metadata descriptor
%%%===================================================================

%% @private
-spec add_descriptor(graph_state(), binary()) -> graph_state().
add_descriptor(State, RootId) ->
    Entity = #{
        <<"@id">> => <<"ro-crate-metadata.json">>,
        <<"@type">> => <<"CreativeWork">>,
        <<"conformsTo">> => #{<<"@id">> => ?RO_CRATE_CONFORMSTO},
        <<"about">> => #{<<"@id">> => RootId}
    },
    put_entity(State, <<"ro-crate-metadata.json">>, Entity).


%%%===================================================================
%%% Phase 2 - root dataset
%%%===================================================================

%% @private
-spec add_root_dataset(graph_state(), #imo_record{}, binary()) -> graph_state().
add_root_dataset(State0, Imo, RootId) ->
    Titles = safe_list(Imo#imo_record.titles),
    {PrimaryTitle, AltNames} = select_dataset_titles(Titles),

    %% name (required)
    Name = case PrimaryTitle of
        undefined -> <<"Untitled Dataset">>;
        N -> N
    end,

    %% alternateName from all remaining non-empty titles

    %% description (REQUIRED) - join all descriptions in source order
    DescVals = [V || #imo_description{value = V} <-
        safe_list(Imo#imo_record.descriptions), V =/= undefined, V =/= <<>>],
    Description = case DescVals of
        [] -> <<"No description available.">>;
        _ -> lists:foldl(fun(V, <<>>) -> V;
                            (V, Acc) -> <<Acc/binary, "\n\n", V/binary>>
                         end, <<>>, DescVals)
    end,

    %% datePublished (REQUIRED by RO-Crate 1.2)
    DatePublished = case choose_date_published(Imo) of
        undefined ->
            %% Keep RO-Crate valid even when source metadata omits publication dates.
            {{Y, M, D}, _} = calendar:universal_time(),
            iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D]));
        D -> D
    end,

    Base = #{
        <<"@id">> => RootId,
        <<"@type">> => <<"Dataset">>,
        <<"name">> => Name,
        <<"description">> => Description,
        <<"datePublished">> => DatePublished
    },

    D1 = case AltNames of
        [] -> Base;
        _ -> Base#{<<"alternateName">> => AltNames}
    end,

    %% keywords from subjects
    {D2, State1} = build_keywords(D1, State0, safe_list(Imo#imo_record.subjects)),

    %% inLanguage - include all languages
    LangVals = [V || #imo_term{value = V} <-
        safe_list(Imo#imo_record.languages), V =/= undefined],
    D3 = maybe_set(<<"inLanguage">>, LangVals, D2),

    %% creator, contributor, publisher
    {CreatorRefs, State2} = build_agent_refs(State1,
        safe_list(Imo#imo_record.creators), person),
    {ContribRefs, State3} = build_agent_refs(State2,
        safe_list(Imo#imo_record.contributors), person),
    {PublisherRefs0, State4_0} = build_agent_refs(State3,
        safe_list(Imo#imo_record.publishers), org),

    %% Fallback publisher: Onezone domain as Organization if no publisher in IMO
    {PublisherRefs, State4} = case PublisherRefs0 of
        [] ->
            ZoneDomain = oneprovider:get_oz_domain(),
            ZoneUrl = <<"https://", ZoneDomain/binary>>,
            FallbackSt = put_entity(State4_0, ZoneUrl, #{
                <<"@id">> => ZoneUrl,
                <<"@type">> => <<"Organization">>,
                <<"name">> => ZoneDomain
            }),
            {[#{<<"@id">> => ZoneUrl}], FallbackSt};
        _ ->
            {PublisherRefs0, State4_0}
    end,

    D4 = maybe_set(<<"creator">>, CreatorRefs,
          maybe_set(<<"contributor">>, ContribRefs,
          D3#{<<"publisher">> => PublisherRefs})),

    %% license is not yet supported dynamically, always hardcoded.
    %% TODO: VFS-XXXX resolve license from handle/share metadata when supported.
    LicenseId = <<"https://creativecommons.org/publicdomain/zero/1.0/">>,
    State4b = put_entity(State4, LicenseId, #{
        <<"@id">> => LicenseId,
        <<"@type">> => <<"CreativeWork">>,
        <<"name">> => <<"CC0 1.0 Universal">>,
        <<"url">> => LicenseId
    }),
    D4b = D4#{<<"license">> => #{<<"@id">> => LicenseId}},

    %% dcterms:rights from IMO rights
    D5 = add_rights_to_dataset(D4b, safe_list(Imo#imo_record.rights)),

    %% spatialCoverage from spatial text values
    SpatialTexts = [V || #imo_term{value = V} <-
        safe_list(Imo#imo_record.spatial),
        V =/= undefined],

    %% about - DefinedTerm refs for structured subjects (with value_uri)
    {AboutRefs, State5} = build_about_refs(State4b,
        safe_list(Imo#imo_record.subjects)),

    %% Collect simple list-valued properties via maybe_set
    TermValues = fun(Field) ->
        [V || #imo_term{value = V} <- safe_list(Field), V =/= undefined]
    end,
    Dates = safe_list(Imo#imo_record.dates),
    SourceVals = TermValues(Imo#imo_record.sources),
    %% material: wrap URIs as @id refs for linked-data linking
    MaterialRefs = [as_link_or_text(V) || V <- TermValues(Imo#imo_record.medium)],

    D6 = lists:foldl(fun({K, Vs}, Acc) -> maybe_set(K, Vs, Acc) end, D5, [
        {<<"spatialCoverage">>, SpatialTexts},
        {<<"material">>, MaterialRefs},
        {<<"dcterms:extent">>, safe_list(Imo#imo_record.extent)},
        {<<"dcterms:coverage">>, TermValues(Imo#imo_record.coverage)},
        {<<"about">>, AboutRefs},
        {<<"encodingFormat">>, TermValues(Imo#imo_record.formats)},
        {<<"contentSize">>, safe_list(Imo#imo_record.sizes)},
        {<<"temporalCoverage">>, TermValues(Imo#imo_record.temporal)},
        {<<"isBasedOn">>, [as_link_or_text(S) || S <- SourceVals]}
    ]),

    %% dateCreated, dateModified
    D8 = maybe_set_field(<<"dateCreated">>,
        find_date_by_type(Dates, <<"Created">>),
        maybe_set_field(<<"dateModified">>,
            find_date_by_type(Dates, <<"Updated">>), D6)),

    %% access info - all public shares are openly accessible
    D9 = D8#{
        <<"isAccessibleForFree">> => true,
        <<"conditionsOfAccess">> => <<"Open access">>,
        <<"dcterms:accessRights">> => #{
            <<"@type">> => <<"DefinedTerm">>,
            <<"@id">> => <<"http://purl.org/coar/access_right/c_abf2">>,
            <<"name">> => <<"Open access">>,
            <<"termCode">> => <<"c_abf2">>,
            <<"inDefinedTermSet">> => <<"https://vocabularies.coar-repositories.org/access_rights/">>
        }
    },

    %% provenance - crosswalk source schema
    D10 = case Imo#imo_record.source_schema of
        undefined -> D9;
        Schema ->
            D9#{<<"prov:wasDerivedFrom">> => #{
                <<"@type">> => <<"prov:Entity">>,
                <<"name">> => <<"Metadata crosswalk from ",
                    (atom_to_binary(Schema))/binary>>
            }}
    end,

    put_entity(State5, RootId, D10).


%%%===================================================================
%%% Phase 3 - identifier entities
%%%===================================================================

%% @private
%% @doc Creates PropertyValue entities for identifiers.
%% Resolves DOI/Handle to URL when possible.
-spec add_identifier_entities(graph_state(), #imo_record{}, binary()) ->
    graph_state().
add_identifier_entities(State, Imo, RootId) ->
    Identifiers = safe_list(Imo#imo_record.identifiers),
    {IdRefsRev, State2} = lists:foldl(
        fun(#imo_identifier{value = V, type = T}, {Refs, St}) ->
            case V of
                undefined ->
                    {Refs, St};
                _ ->
                    {Id, St2} = next_id(St, id),
                    Entity0 = #{
                        <<"@id">> => Id,
                        <<"@type">> => <<"PropertyValue">>,
                        <<"value">> => V
                    },
                    E1 = maybe_set_field(<<"propertyID">>, T, Entity0),
                    E2 = case identifier_to_url(V, T) of
                        undefined -> E1;
                        Url -> E1#{<<"url">> => Url}
                    end,
                    St3 = put_entity(St2, Id, E2),
                    {[#{<<"@id">> => Id} | Refs], St3}
            end
        end, {[], State}, Identifiers),
    State3 = set_on_root(State2, RootId, <<"identifier">>, lists:reverse(IdRefsRev)),

    %% cite-as: if there is a primary identifier with a resolvable URL,
    %% set it directly on the root dataset as `cite-as` (persistent citation link)
    maybe_set_cite_as(State3, Identifiers, RootId).

%% @private Sets `cite-as` on root dataset from the primary identifier
%% (is_primary = true) as the persistent citation link (cite-as).
-spec maybe_set_cite_as(graph_state(), [#imo_identifier{}], binary()) ->
    graph_state().
maybe_set_cite_as(State, Identifiers, RootId) ->
    PrimaryUrl = lists:foldl(fun
        (_, Found) when Found =/= undefined -> Found;
        (#imo_identifier{value = V, type = T, is_primary = true}, undefined)
          when V =/= undefined ->
            identifier_to_url(V, T);
        (_, Acc) -> Acc
    end, undefined, Identifiers),
    case PrimaryUrl of
        undefined -> State;
        Url -> set_on_root(State, RootId, <<"cite-as">>, Url)
    end.

%% @private Attempts to build a resolvable URL from identifier value + type.
-spec identifier_to_url(binary(), undefined | binary()) -> undefined | binary().
identifier_to_url(Value, <<"DOI">>) ->
    case Value of
        <<"https://doi.org/", _/binary>> -> Value;
        <<"http://doi.org/", _/binary>> -> Value;
        <<"10.", _/binary>> -> <<"https://doi.org/", Value/binary>>;
        _ -> undefined
    end;
identifier_to_url(Value, <<"Handle">>) ->
    case Value of
        <<"https://hdl.handle.net/", _/binary>> -> Value;
        <<"http://hdl.handle.net/", _/binary>> -> Value;
        <<"hdl:", Rest/binary>> -> <<"https://hdl.handle.net/", Rest/binary>>;
        _ -> <<"https://hdl.handle.net/", Value/binary>>
    end;
identifier_to_url(Value, <<"URL">>) -> Value;
identifier_to_url(Value, <<"URI">>) -> Value;
identifier_to_url(_Value, _Type) -> undefined.

%% @private Normalises a value intended for use as @id of an entity.
%% If an explicit identifier type is provided, uses identifier_to_url/2.
%% Otherwise, auto-detects bare DOIs ("10.xxxx/...") and Handle URI
%% scheme ("hdl:...") and converts them to resolvable HTTP URIs.
%% Values that are already absolute HTTP(S) URIs pass through unchanged.
-spec normalize_entity_id(binary(), undefined | binary()) -> binary().
normalize_entity_id(Value, Type) when Type =/= undefined ->
    case identifier_to_url(Value, Type) of
        undefined -> Value;
        Url -> Url
    end;
normalize_entity_id(<<"https://", _/binary>> = Value, _) -> Value;
normalize_entity_id(<<"http://", _/binary>> = Value, _) -> Value;
normalize_entity_id(<<"10.", _/binary>> = Value, _) ->
    <<"https://doi.org/", Value/binary>>;
normalize_entity_id(<<"hdl:", Rest/binary>>, _) ->
    <<"https://hdl.handle.net/", Rest/binary>>;
normalize_entity_id(Value, _) -> Value.


%%%===================================================================
%%% Phase 4 - data entities (File / MediaObject)
%%%===================================================================

%% @private
%% @doc Builds File/MediaObject entities from representations
%% with relation = media_object | undefined. Attached via hasPart.
-spec add_data_entities(graph_state(), #imo_record{}, binary()) ->
    graph_state().
add_data_entities(State, Imo, RootId) ->
    Reps = safe_list(Imo#imo_record.digital_representations),
    DataReps = [R || R <- Reps,
        R#imo_digital_representation.relation =:= media_object orelse
        R#imo_digital_representation.relation =:= undefined],
    {FileRefsRev, State2} = lists:foldl(fun(Rep, {Refs, St}) ->
        {Ref, St2} = build_file_entity(St, Rep),
        {[Ref | Refs], St2}
    end, {[], State}, DataReps),
    append_to_root(State2, RootId, <<"hasPart">>, lists:reverse(FileRefsRev)).

%% @private
-spec build_file_entity(graph_state(), #imo_digital_representation{}) ->
    {json_utils:json_map(), graph_state()}.
build_file_entity(State, Rep) ->
    {FileId, State2} = choose_rep_id(State, Rep),
    Type = case Rep#imo_digital_representation.relation of
        media_object -> [<<"File">>, <<"MediaObject">>];
        _ -> <<"File">>
    end,
    Base = #{<<"@id">> => FileId, <<"@type">> => Type},

    E1 = add_common_rep_fields(Base, Rep),

    %% url
    E2 = maybe_set_field(<<"url">>,
        Rep#imo_digital_representation.uri, E1),

    %% creator
    {RepCreatorRefs, State3} = build_agent_refs(State2,
        safe_list(Rep#imo_digital_representation.creators), person),
    E3 = maybe_set(<<"creator">>, RepCreatorRefs, E2),

    %% license - hardcoded (same as root dataset)
    E4 = E3#{<<"license">> => #{<<"@id">> =>
        <<"https://creativecommons.org/publicdomain/zero/1.0/">>}},

    %% dateCreated
    E5 = maybe_set_field(<<"dateCreated">>,
        Rep#imo_digital_representation.created, E4),

    %% identifier from first rep-level identifier
    E6 = case safe_list(Rep#imo_digital_representation.identifiers) of
        [#imo_identifier{value = IdVal} | _] when IdVal =/= undefined ->
            E5#{<<"identifier">> => IdVal};
        _ -> E5
    end,

    %% isBasedOn from is_format_of (as @id refs)
    E7 = case safe_list(Rep#imo_digital_representation.is_format_of) of
        [] -> E6;
        IFOs -> E6#{<<"isBasedOn">> => [#{<<"@id">> => U} || U <- IFOs]}
    end,

    %% subjectOf from is_referenced_by (paradata/docs about this file)
    E8 = case safe_list(Rep#imo_digital_representation.is_referenced_by) of
        [] -> E7;
        IRBs -> E7#{<<"subjectOf">> =>
            [#{<<"@id">> => U, <<"@type">> => <<"CreativeWork">>} || U <- IRBs]}
    end,

    State4 = put_entity(State3, FileId, E8),
    {#{<<"@id">> => FileId}, State4}.


%%%===================================================================
%%% Phase 5 - distribution entities (DataDownload)
%%%===================================================================

%% @private
%% @doc Builds DataDownload entities from representations
%% with relation = data_download. Attached via distribution.
-spec add_distribution_entities(graph_state(), #imo_record{}, binary()) ->
    graph_state().
add_distribution_entities(State, Imo, RootId) ->
    Reps = safe_list(Imo#imo_record.digital_representations),
    DistReps = [R || R <- Reps,
        R#imo_digital_representation.relation =:= data_download],
    {DistRefsRev, State2} = lists:foldl(fun(Rep, {Refs, St}) ->
        {Ref, St2} = build_distribution_entity(St, Rep),
        {[Ref | Refs], St2}
    end, {[], State}, DistReps),
    append_to_root(State2, RootId, <<"distribution">>,
        lists:reverse(DistRefsRev)).

%% @private
-spec build_distribution_entity(graph_state(), #imo_digital_representation{}) ->
    {json_utils:json_map(), graph_state()}.
build_distribution_entity(State, Rep) ->
    {DistId, State2} = choose_rep_id(State, Rep),
    Base = #{<<"@id">> => DistId, <<"@type">> => <<"DataDownload">>},
    E1 = add_common_rep_fields(Base, Rep),

    %% contentUrl from uri
    E2 = maybe_set_field(<<"contentUrl">>,
        Rep#imo_digital_representation.uri, E1),

    State3 = put_entity(State2, DistId, E2),
    {#{<<"@id">> => DistId}, State3}.


%%%===================================================================
%%% Phase 6 - WebPage entities
%%%===================================================================

%% @private
%% @doc Builds WebPage entities from representations
%% with relation = web_page. Attached via subjectOf.
-spec add_webpage_entities(graph_state(), #imo_record{}, binary()) ->
    graph_state().
add_webpage_entities(State, Imo, RootId) ->
    Reps = safe_list(Imo#imo_record.digital_representations),
    WebReps = [R || R <- Reps,
        R#imo_digital_representation.relation =:= web_page],
    {WebRefsRev, State2} = lists:foldl(fun(Rep, {Refs, St}) ->
        {Ref, St2} = build_webpage_entity(St, Rep),
        {[Ref | Refs], St2}
    end, {[], State}, WebReps),
    append_to_root(State2, RootId, <<"subjectOf">>,
        lists:reverse(WebRefsRev)).

%% @private
-spec build_webpage_entity(graph_state(), #imo_digital_representation{}) ->
    {json_utils:json_map(), graph_state()}.
build_webpage_entity(State, Rep) ->
    {WebId, State2} = choose_rep_id(State, Rep),
    Base = #{<<"@id">> => WebId, <<"@type">> => <<"WebPage">>},
    E1 = add_common_rep_fields(Base, Rep),

    %% url
    E2 = maybe_set_field(<<"url">>,
        Rep#imo_digital_representation.uri, E1),

    State3 = put_entity(State2, WebId, E2),
    {#{<<"@id">> => WebId}, State3}.


%%%===================================================================
%%% Phase 7 - relation entities
%%%===================================================================

%% @private
%% @doc Maps imo_related_resource to schema.org properties on root.
%% Mapped schema.org relations become CreativeWork entities.
%% Unknown/missing relation types are preserved as dcterms:relation values.
-spec add_relation_entities(graph_state(), #imo_record{}, binary()) ->
    graph_state().
add_relation_entities(State, Imo, RootId) ->
    Relations = safe_list(Imo#imo_record.relations),
    lists:foldl(fun(#imo_related_resource{value = V, identifier_type = IT,
                                          relation_type = RT}, St) ->
        case {V, relation_type_to_property(RT)} of
            {undefined, _} ->
                St;
            {RawVal, <<"dcterms:relation">>} ->
                Val = normalize_entity_id(RawVal, IT),
                append_to_root(St, RootId, <<"dcterms:relation">>, [as_link_or_text(Val)]);
            {RawVal, Property} ->
                Val = normalize_entity_id(RawVal, IT),
                Entity = #{
                    <<"@id">> => Val,
                    <<"@type">> => <<"CreativeWork">>
                },
                St2 = put_entity(St, Val, Entity),
                append_to_root(St2, RootId, Property, [#{<<"@id">> => Val}])
        end
    end, State, Relations).

%% @private Maps DataCite relationType to a schema.org property.
%% Unknown or missing relation types are preserved as dcterms:relation.
-spec relation_type_to_property(undefined | binary()) -> binary().
relation_type_to_property(undefined) -> <<"dcterms:relation">>;
relation_type_to_property(<<"Cites">>) -> <<"citation">>;
relation_type_to_property(<<"References">>) -> <<"citation">>;
relation_type_to_property(<<"IsPartOf">>) -> <<"isPartOf">>;
relation_type_to_property(<<"HasPart">>) -> <<"hasPart">>;
relation_type_to_property(<<"IsVersionOf">>) -> <<"isBasedOn">>;
relation_type_to_property(<<"IsDerivedFrom">>) -> <<"isBasedOn">>;
relation_type_to_property(<<"Continues">>) -> <<"isBasedOn">>;
relation_type_to_property(<<"IsIdenticalTo">>) -> <<"sameAs">>;
relation_type_to_property(<<"IsDocumentedBy">>) -> <<"subjectOf">>;
relation_type_to_property(<<"Documents">>) -> <<"about">>;
relation_type_to_property(<<"IsSupplementTo">>) -> <<"isPartOf">>;
relation_type_to_property(_) -> <<"dcterms:relation">>.


%%%===================================================================
%%% Phase 8 - funding entities
%%%===================================================================

%% @private
%% @doc Creates Grant + funder Organization entities. Attached via funding.
-spec add_funding_entities(graph_state(), #imo_record{}, binary()) ->
    graph_state().
add_funding_entities(State, Imo, RootId) ->
    FundingRefs = safe_list(Imo#imo_record.funding_references),
    {GrantRefsRev, State2} = lists:foldl(fun(FR, {Refs, St}) ->
        {Ref, St2} = build_grant_entity(St, FR),
        {[Ref | Refs], St2}
    end, {[], State}, FundingRefs),
    append_to_root(State2, RootId, <<"funding">>,
        lists:reverse(GrantRefsRev)).

%% @private
-spec build_grant_entity(graph_state(), #imo_funding_reference{}) ->
    {json_utils:json_map(), graph_state()}.
build_grant_entity(State, FR) ->
    {GrantId, State2} = next_id(State, grant),

    %% Build funder Organization entity
    {FunderRef, State3} = build_funder_entity(State2, FR),

    Base = #{
        <<"@id">> => GrantId,
        <<"@type">> => <<"Grant">>
    },
    E1 = maybe_set_field(<<"name">>,
        FR#imo_funding_reference.award_title, Base),
    E2 = maybe_set_field(<<"identifier">>,
        FR#imo_funding_reference.award_number, E1),
    E3 = maybe_set_field(<<"url">>,
        FR#imo_funding_reference.award_uri, E2),
    E4 = case FunderRef of
        undefined -> E3;
        _ -> E3#{<<"funder">> => FunderRef}
    end,

    State4 = put_entity(State3, GrantId, E4),
    {#{<<"@id">> => GrantId}, State4}.

%% @private
-spec build_funder_entity(graph_state(), #imo_funding_reference{}) ->
    {undefined | json_utils:json_map(), graph_state()}.
build_funder_entity(State, FR) ->
    case FR#imo_funding_reference.funder_name of
        undefined ->
            {undefined, State};
        FunderName ->
            {FunderId, State2} = case FR#imo_funding_reference.funder_identifier of
                undefined -> next_id(State, funder);
                FId ->
                    FIdType = FR#imo_funding_reference.funder_identifier_type,
                    {normalize_entity_id(FId, FIdType), State}
            end,
            Entity = #{
                <<"@id">> => FunderId,
                <<"@type">> => <<"Organization">>,
                <<"name">> => FunderName
            },
            State3 = put_entity(State2, FunderId, Entity),
            {#{<<"@id">> => FunderId}, State3}
    end.


%%%===================================================================
%%% Internal - representation helpers
%%%===================================================================

%% @private Chooses @id for a representation: prefer URI, then id,
%% then generate a local id.
-spec choose_rep_id(graph_state(), #imo_digital_representation{}) ->
    {binary(), graph_state()}.
choose_rep_id(State, Rep) ->
    case {Rep#imo_digital_representation.uri,
          Rep#imo_digital_representation.id} of
        {undefined, undefined} -> next_id(State, file);
        {undefined, SomeId} -> {SomeId, State};
        {SomeUri, _} -> {SomeUri, State}
    end.

%% @private Adds fields common to all representation entity types:
%% encodingFormat and description.
-spec add_common_rep_fields(json_utils:json_map(),
    #imo_digital_representation{}) -> json_utils:json_map().
add_common_rep_fields(Entity, Rep) ->
    %% encodingFormat from first format value
    E1 = case first_defined_value(
            safe_list(Rep#imo_digital_representation.formats),
            fun(#imo_term{value = V}) -> V end) of
        undefined -> Entity;
        FV -> Entity#{<<"encodingFormat">> => FV}
    end,
    %% description - join all descriptions, last first
    RepDescVals = lists:reverse([V || #imo_description{value = V} <-
        safe_list(Rep#imo_digital_representation.descriptions), V =/= undefined]),
    case RepDescVals of
        [] -> E1;
        _ -> E1#{<<"description">> => lists:foldl(
            fun(V, <<>>) -> V; (V, Acc) -> <<Acc/binary, "\n\n", V/binary>> end,
            <<>>, RepDescVals)}
    end.


%%%===================================================================
%%% Internal - keywords / subject entities
%%%===================================================================

%% @private Builds keywords as plain text from subjects.
%% Structured linking (DefinedTerm entities) is handled by build_about_refs.
-spec build_keywords(json_utils:json_map(), graph_state(),
    [#imo_subject{}]) -> {json_utils:json_map(), graph_state()}.
build_keywords(Dataset, State, Subjects) ->
    KW = [V || #imo_subject{value = V} <- Subjects,
        V =/= undefined, V =/= <<>>],
    case KW of
        [] -> {Dataset, State};
        _ -> {Dataset#{<<"keywords">> => KW}, State}
    end.

%% @private Builds about refs - DefinedTerm @id references for subjects
%% that have a value_uri (controlled vocabulary entries).
-spec build_about_refs(graph_state(), [#imo_subject{}]) ->
    {[json_utils:json_map()], graph_state()}.
build_about_refs(State, Subjects) ->
    {RefsRev, FinalState} = lists:foldl(fun(Sub, {Refs, St}) ->
        case Sub#imo_subject.value_uri of
            undefined -> {Refs, St};
            Uri ->
                Term = #{<<"@id">> => Uri, <<"@type">> => <<"DefinedTerm">>},
                T1 = maybe_set_field(<<"name">>, Sub#imo_subject.value, Term),
                T2 = case Sub#imo_subject.scheme_uri of
                    undefined -> T1;
                    SUri -> T1#{<<"inDefinedTermSet">> => SUri}
                end,
                St2 = put_entity(St, Uri, T2),
                {[#{<<"@id">> => Uri} | Refs], St2}
        end
    end, {[], State}, Subjects),
    {lists:reverse(RefsRev), FinalState}.


%%%===================================================================
%%% Internal - agent entities
%%%===================================================================

%% @private
-spec build_agent_refs(graph_state(), [#imo_agent{}], person | org) ->
    {[json_utils:json_map()], graph_state()}.
build_agent_refs(State, Agents, DefaultKind) ->
    {RefsRev, FinalState} = lists:foldl(fun(Agent, {Refs, St}) ->
        {Ref, St2} = ensure_agent_entity(St, Agent, DefaultKind),
        {[Ref | Refs], St2}
    end, {[], State}, Agents),
    {lists:reverse(RefsRev), FinalState}.

%% @private
-spec ensure_agent_entity(graph_state(), #imo_agent{}, person | org) ->
    {json_utils:json_map(), graph_state()}.
ensure_agent_entity(State, Agent, DefaultKind) ->
    AgentUri = Agent#imo_agent.uri,
    AgentIds = safe_list(Agent#imo_agent.identifiers),

    %% Choose @id: prefer ORCID/ROR URI, then agent URI, then generate
    {Id, State2} = choose_agent_id(State, AgentUri, AgentIds, DefaultKind),

    GivenName = Agent#imo_agent.given_name,
    FamilyName = Agent#imo_agent.family_name,

    %% Determine @type:
    %%   1. ORCID in @id forces Person; ROR forces Organization.
    %%   2. Explicit name_type overrides default.
    %%   3. Fallback: creator/contributor -> Person, publisher -> Organization.
    IdSchemeKind = agent_kind_from_id(Id),
    Kind = case IdSchemeKind of
        person -> <<"Person">>;
        org -> <<"Organization">>;
        undefined ->
            case Agent#imo_agent.name_type of
                <<"Organizational">> -> <<"Organization">>;
                <<"Personal">> -> <<"Person">>;
                _ when DefaultKind =:= org -> <<"Organization">>;
                _ -> <<"Person">>
            end
    end,

    %% Agent name, fallback to given+family or "Unknown"
    AgentName = case Agent#imo_agent.name of
        undefined -> compose_agent_name(GivenName, FamilyName);
        <<>> -> compose_agent_name(GivenName, FamilyName);
        N -> N
    end,

    Base = #{<<"@id">> => Id, <<"@type">> => Kind, <<"name">> => AgentName},

    E1 = maybe_set_field(<<"givenName">>, GivenName, Base),
    E2 = maybe_set_field(<<"familyName">>, FamilyName, E1),

    %% Affiliations
    {AffRefs, State3} = build_affiliation_refs(State2,
        safe_list(Agent#imo_agent.affiliations)),
    E3 = case AffRefs of
        [] -> E2;
        [SingleAff] -> E2#{<<"affiliation">> => SingleAff};
        _ -> E2#{<<"affiliation">> => AffRefs}
    end,

    State4 = put_entity(State3, Id, E3),
    {#{<<"@id">> => Id}, State4}.

%% @private
-spec choose_agent_id(graph_state(), undefined | binary(),
    [#imo_agent_identifier{}], atom()) -> {binary(), graph_state()}.
choose_agent_id(State, AgentUri, AgentIds, DefaultKind) ->
    %% Try to find ORCID, ROR, or ISNI URI from identifiers
    KnownUri = lists:foldl(fun
        (_, Found) when Found =/= undefined -> Found;
        (AId, undefined) ->
            AIdValue = AId#imo_agent_identifier.value,
            case {AId#imo_agent_identifier.scheme, AIdValue} of
                {_, undefined} -> undefined;
                {<<"ORCID">>, _} -> ensure_orcid_url(AIdValue);
                {<<"ROR">>, _} -> ensure_ror_url(AIdValue);
                {<<"ISNI">>, _} -> AIdValue;
                _ -> undefined
            end
    end, undefined, AgentIds),
    case KnownUri of
        undefined when AgentUri =/= undefined -> {AgentUri, State};
        undefined -> next_id(State, DefaultKind);
        Uri -> {Uri, State}
    end.

%% @private Infers agent kind from @id URI scheme.
-spec agent_kind_from_id(binary()) -> person | org | undefined.
agent_kind_from_id(<<"https://orcid.org/", _/binary>>) -> person;
agent_kind_from_id(<<"https://ror.org/", _/binary>>) -> org;
agent_kind_from_id(_) -> undefined.

%% @private
-spec build_affiliation_refs(graph_state(), [#imo_affiliation{}]) ->
    {[json_utils:json_map()], graph_state()}.
build_affiliation_refs(State, Affiliations) ->
    {RefsRev, FinalState} = lists:foldl(fun(Aff, {Refs, St}) ->
        AffName = case Aff#imo_affiliation.name of
            undefined -> <<"Unknown Organization">>;
            <<>> -> <<"Unknown Organization">>;
            AN -> AN
        end,
        AffIdentifier = Aff#imo_affiliation.identifier,
        {Id, St2} = case AffIdentifier of
            undefined -> next_id(St, org);
            _ -> {AffIdentifier, St}
        end,
        Entity = #{
            <<"@id">> => Id,
            <<"@type">> => <<"Organization">>,
            <<"name">> => AffName
        },
        St3 = put_entity(St2, Id, Entity),
        {[#{<<"@id">> => Id} | Refs], St3}
    end, {[], State}, Affiliations),
    {lists:reverse(RefsRev), FinalState}.


%%%===================================================================
%%% Internal - rights
%%%===================================================================

%% @private Maps IMO rights to dcterms:rights on a dataset map.
%% URI values become {"@id": uri}; text values remain strings.
-spec add_rights_to_dataset(json_utils:json_map(), [#imo_rights{}]) ->
    json_utils:json_map().
add_rights_to_dataset(Dataset, []) -> Dataset;
add_rights_to_dataset(Dataset, Rights) ->
    Values = lists:filtermap(fun
        (#imo_rights{uri = Uri}) when Uri =/= undefined ->
            {true, #{<<"@type">> => <<"dcterms:RightsStatement">>, <<"@id">> => Uri}};
        (#imo_rights{text = Text}) when Text =/= undefined -> {true, Text};
        (_) -> false
    end, Rights),
    case Values of
        [] -> Dataset;
        [Single] -> Dataset#{<<"dcterms:rights">> => Single};
        _ -> Dataset#{<<"dcterms:rights">> => Values}
    end.

%%%===================================================================
%%% Internal - helpers
%%%===================================================================

%% @private
-spec choose_date_published(#imo_record{}) -> binary() | undefined.
choose_date_published(Imo) ->
    Dates = safe_list(Imo#imo_record.dates),
    %% Try: publication_year first, then Issued date, then any date
    case Imo#imo_record.publication_year of
        undefined ->
            case find_date_by_type(Dates, <<"Issued">>) of
                undefined ->
                    first_defined_value(Dates,
                        fun(#imo_date{value = V}) -> V end);
                Date -> Date
            end;
        Year -> Year
    end.

%% @private
-spec find_date_by_type([#imo_date{}], binary()) -> binary() | undefined.
find_date_by_type([], _Type) -> undefined;
find_date_by_type([#imo_date{value = V, date_type = Type} | _Rest], Type)
  when V =/= undefined -> V;
find_date_by_type([_ | Rest], Type) ->
    find_date_by_type(Rest, Type).

%% @private
maybe_set(_Key, [], Map) -> Map;
maybe_set(Key, [Single], Map) -> Map#{Key => Single};
maybe_set(Key, List, Map) -> Map#{Key => List}.

%% @private
maybe_set_field(_Key, undefined, Map) -> Map;
maybe_set_field(Key, Value, Map) -> Map#{Key => Value}.

%% @private Converts undefined to [], leaves lists unchanged.
-spec safe_list(undefined | list()) -> list().
safe_list(undefined) -> [];
safe_list(L) when is_list(L) -> L.

%% @private Picks a primary title and remaining alternate titles.
%% Primary title preference:
%%   1. first non-AlternativeTitle
%%   2. fallback: first non-empty title
-spec select_dataset_titles([#imo_title{}]) -> {undefined | binary(), [binary()]}.
select_dataset_titles(Titles) ->
    TitlePairs = [{V, TT} || #imo_title{value = V, title_type = TT} <- Titles,
        V =/= undefined, V =/= <<>>],
    case take_first_non_alternative_title(TitlePairs) of
        {undefined, []} ->
            {undefined, []};
        {undefined, [{Primary, _} | Rest]} ->
            {Primary, [V || {V, _} <- Rest]};
        {{Primary, _}, Rest} ->
            {Primary, [V || {V, _} <- Rest]}
    end.

%% @private
-spec take_first_non_alternative_title([{binary(), undefined | binary()}]) ->
    {undefined | {binary(), undefined | binary()},
        [{binary(), undefined | binary()}]}.
take_first_non_alternative_title([]) ->
    {undefined, []};
take_first_non_alternative_title([{_V, TT} = Pair | T]) ->
    case TT =:= <<"AlternativeTitle">> of
        false ->
            {Pair, T};
        true ->
            {Found, Rest} = take_first_non_alternative_title(T),
            {Found, [Pair | Rest]}
    end.

%% @private Returns the first non-undefined value extracted by Fun from
%% a list of records, or undefined if all are undefined/empty.
-spec first_defined_value(list(), fun((tuple()) -> term())) ->
    term() | undefined.
first_defined_value([], _Fun) -> undefined;
first_defined_value([H | T], Fun) ->
    case Fun(H) of
        undefined -> first_defined_value(T, Fun);
        V -> V
    end.

%% @private Builds an agent display name from given + family name.
-spec compose_agent_name(undefined | binary(), undefined | binary()) ->
    binary().
compose_agent_name(undefined, undefined) -> <<"Unknown">>;
compose_agent_name(undefined, Family) -> Family;
compose_agent_name(Given, undefined) -> Given;
compose_agent_name(Given, Family) -> <<Given/binary, " ", Family/binary>>.

%% @private Wraps HTTP(S) URIs as @id refs, keeps plain text as-is.
-spec as_link_or_text(binary()) -> binary() | json_utils:json_map().
as_link_or_text(<<"https://", _/binary>> = Uri) -> #{<<"@id">> => Uri};
as_link_or_text(<<"http://", _/binary>> = Uri) -> #{<<"@id">> => Uri};
as_link_or_text(Text) -> Text.

%% @private
ensure_orcid_url(<<"https://orcid.org/", _/binary>> = Url) -> Url;
ensure_orcid_url(<<"http://orcid.org/", Rest/binary>>) ->
    <<"https://orcid.org/", Rest/binary>>;
ensure_orcid_url(OrcidId) -> <<"https://orcid.org/", OrcidId/binary>>.

%% @private
ensure_ror_url(<<"https://ror.org/", _/binary>> = Url) -> Url;
ensure_ror_url(RorId) -> <<"https://ror.org/", RorId/binary>>.
