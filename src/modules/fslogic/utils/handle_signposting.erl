%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Implements FAIR Signposting for shared file resources served by
%%% the provider (op-worker).
%%%
%%% All URLs pointing to the share landing page, metadata endpoints,
%%% and OAI-PMH are on Onezone (OZ), while content download URLs
%%% point to this provider.  The module builds a full RFC 9264
%%% linkset document including:
%%%   - cite-as          (persistent identifier / DOI)
%%%   - type             (Schema.org Dataset + AboutPage)
%%%   - item             (content download URLs – root tar on OZ + per-file on provider)
%%%   - describedby      (JSON-LD manifest, metadata XML, OAI-PMH)
%%%   - reverse anchors  (describes, collection)
%%%
%%% @see https://signposting.org/FAIR/
%%% @end
%%%-------------------------------------------------------------------
-module(handle_signposting).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/datastore/datastore_models.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include("proto/oneclient/fuse_messages.hrl").
-include_lib("ctool/include/logging.hrl").

-define(MAX_LINKSET_ITEMS, 1000).

-export([
    build_linkset_json/4
]).

-type signposting_tuple() ::
    {binary(), binary()} |
    {binary(), binary(), binary()} |
    {binary(), binary(), binary(), binary() | undefined} |
    {binary(), binary(), binary(), binary() | undefined, binary() | undefined}.

%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc
%% Builds the full linkset JSON document for a shared file resource.
%%
%% Collects all content items (root tar archive on OZ + individual files
%% on the provider), metadata links, type and cite-as, then produces:
%%   1. Landing page anchor with all forward relations.
%%   2. Reverse anchors for bidirectional navigation (FAIR Level 2).
%% @end
%%--------------------------------------------------------------------
-spec build_linkset_json(session:id(), file_id:file_guid(),
    od_share:id(), od_handle:id() | undefined) -> json_utils:json_map().
build_linkset_json(SessionId, FileGuid, ShareId, HandleId) ->
    OzUrl      = oneprovider:get_oz_url(),
    LandingUrl = <<OzUrl/binary, "/share/", ShareId/binary>>,
    Items      = build_all_items(SessionId, FileGuid),
    SignData   = build_signposting_data(ShareId, HandleId, FileGuid, Items),

    Grouped = lists:foldl(fun(Tuple, Acc) ->
        {Rel, Entry} = signposting_tuple_to_linkset_entry(Tuple),
        maps:update_with(Rel, fun(L) -> L ++ [Entry] end, [Entry], Acc)
    end, #{}, SignData),

    LandingObj = maps:merge(#{<<"anchor">> => LandingUrl}, Grouped),
    ReverseObjs = build_reverse_anchor_objects(LandingUrl, SignData),
    #{<<"linkset">> => [LandingObj | ReverseObjs]}.


%%%===================================================================
%%% Internal — item builders
%%%===================================================================

%%--------------------------------------------------------------------
%% @private
%% @doc
%% Builds all item maps for the linkset, including the root x-tar
%% archive item (on OZ) and individual file items (routed through OZ
%% redirector for failover).
%% @end
%%--------------------------------------------------------------------
-spec build_all_items(session:id(), file_id:file_guid()) ->
    [json_utils:json_map()].
build_all_items(SessionId, FileGuid) ->
    {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
    OzUrl      = oneprovider:get_oz_url(),
    OzContentUrl = <<OzUrl/binary, "/api/v3/onezone/shares/data/",
                     ObjectId/binary, "/content">>,
    {ok, FileAttr} = ?lfm_check(lfm:stat(SessionId, ?FILE_REF(FileGuid), [type, name])),
    RootItem = #{<<"href">> => OzContentUrl,
                 <<"type">> => <<"application/x-tar">>,
                 <<"title">> => FileAttr#file_attr.name},
    ChildItems = case FileAttr#file_attr.type of
        ?DIRECTORY_TYPE ->
            collect_all_children(SessionId, FileGuid, OzUrl,
                #{tune_for_large_continuous_listing => true}, [], ?MAX_LINKSET_ITEMS);
        _ ->
            ChildUrl = <<OzUrl/binary, "/api/v3/onezone/shares/data/",
                         ObjectId/binary, "/content">>,
            {MimeT, MimeS, _} = cow_mimetypes:all(FileAttr#file_attr.name),
            [#{<<"href">> => ChildUrl,
               <<"type">> => <<MimeT/binary, "/", MimeS/binary>>,
               <<"title">> => FileAttr#file_attr.name}]
    end,
    [RootItem | ChildItems].


%%--------------------------------------------------------------------
%% @private
%% @doc
%% Recursively collects all descendant items (files and subdirectories).
%% Subdirectories are included as items and also traversed for their
%% children.  Stops collecting after Remaining items have been gathered.
%% @end
%%--------------------------------------------------------------------
-spec collect_all_children(session:id(), file_id:file_guid(),
    binary(), file_listing:options(), [json_utils:json_map()],
    non_neg_integer()
) -> [json_utils:json_map()].
collect_all_children(_SessionId, _FileGuid, _OzUrl, _ListOpts, Acc, Remaining) when Remaining =< 0 ->
    Acc;
collect_all_children(SessionId, FileGuid, OzUrl, ListOpts, Acc, Remaining) ->
    {ok, Children, PaginationToken} = ?lfm_check(lfm:get_children_attrs(
        SessionId, ?FILE_REF(FileGuid), ListOpts, [guid, name, type]
    )),
    {NewItems, NewRemaining} = lists:foldl(
        fun(_Child, {ItemAcc, 0}) ->
            {ItemAcc, 0};
        (#file_attr{guid = CG, name = CN, type = CT}, {ItemAcc, Rem}) ->
            {ok, ChildId} = file_id:guid_to_objectid(CG),
            ChildUrl = <<OzUrl/binary, "/api/v3/onezone/shares/data/",
                         ChildId/binary, "/content">>,
            case CT of
                ?DIRECTORY_TYPE ->
                    DirItem = #{
                        <<"href">> => ChildUrl,
                        <<"type">> => <<"application/x-tar">>,
                        <<"title">> => CN
                    },
                    SubItems = collect_all_children(
                        SessionId, CG, OzUrl,
                        #{tune_for_large_continuous_listing => true}, [], Rem - 1),
                    {ItemAcc ++ [DirItem | SubItems], Rem - 1 - length(SubItems)};
                _ ->
                    {MimeT, MimeS, _} = cow_mimetypes:all(CN),
                    {ItemAcc ++ [#{
                        <<"href">> => ChildUrl,
                        <<"type">> => <<MimeT/binary, "/", MimeS/binary>>,
                        <<"title">> => CN
                    }], Rem - 1}
            end
        end, {[], Remaining}, Children),
    AllItems = Acc ++ NewItems,
    case NewRemaining =< 0 orelse file_listing:is_finished(PaginationToken) of
        true ->
            AllItems;
        false ->
            collect_all_children(SessionId, FileGuid, OzUrl,
                #{pagination_token => PaginationToken}, AllItems, NewRemaining)
    end.


%%%===================================================================
%%% Internal — signposting data builders
%%%===================================================================

%% @private
-spec build_signposting_data(od_share:id(), od_handle:id() | undefined,
    file_id:file_guid(), [json_utils:json_map()]) -> [signposting_tuple()].
build_signposting_data(ShareId, HandleId, FileGuid, Items) ->
    lists:flatten([
        build_cite_as_data(HandleId),
        build_type_data(),
        build_item_tuples(Items),
        build_describedby(ShareId, HandleId),
        build_content_describedby(FileGuid)
    ]).

%% @private
-spec build_cite_as_data(od_handle:id() | undefined) ->
    [{binary(), binary()}].
build_cite_as_data(undefined) ->
    [];
build_cite_as_data(HandleId) ->
    case handle_logic:get_public_data(?GUEST_SESS_ID, HandleId) of
        {ok, #document{value = #od_handle{public_handle = undefined}}} ->
            [];
        {ok, #document{value = #od_handle{public_handle = PublicHandle}}} ->
            [{<<"cite-as">>, PublicHandle}];
        {error, _} ->
            []
    end.

%% @private
-spec build_type_data() -> [{binary(), binary()}].
build_type_data() ->
    [
        {<<"type">>, <<"https://schema.org/Dataset">>},
        {<<"type">>, <<"https://schema.org/AboutPage">>}
    ].

%%--------------------------------------------------------------------
%% @private
%% @doc
%% Converts item maps into signposting tuples preserving href, type
%% and title.
%% @end
%%--------------------------------------------------------------------
-spec build_item_tuples([json_utils:json_map()]) -> [signposting_tuple()].
build_item_tuples(Items) ->
    lists:map(fun(ItemMap) ->
        Href  = maps:get(<<"href">>, ItemMap),
        Type  = maps:get(<<"type">>, ItemMap, <<"application/octet-stream">>),
        Title = maps:get(<<"title">>, ItemMap, undefined),
        {<<"item">>, Href, Type, undefined, Title}
    end, Items).

%% @private
-spec build_describedby(od_share:id(), od_handle:id() | undefined) ->
    [signposting_tuple()].
build_describedby(ShareId, HandleId) ->
    OzUrl     = oneprovider:get_oz_url(),
    OzDomain  = oneprovider:get_oz_domain(),
    JsonLdUrl  = <<OzUrl/binary, "/share/", ShareId/binary, "/manifest-jsonld">>,
    JsonLdLink = {<<"describedby">>, JsonLdUrl, <<"application/ld+json">>, <<"https://schema.org">>},
    HandleLinks = build_handle_describedby(ShareId, HandleId, OzUrl, OzDomain),
    [JsonLdLink | HandleLinks].

%% @private
-spec build_handle_describedby(od_share:id(), od_handle:id() | undefined,
    binary(), binary()) -> [signposting_tuple()].
build_handle_describedby(_ShareId, undefined, _OzUrl, _OzDomain) ->
    [];
build_handle_describedby(ShareId, HandleId, OzUrl, OzDomain) ->
    case handle_logic:get_public_data(?GUEST_SESS_ID, HandleId) of
        {ok, #document{value = #od_handle{metadata_schema = undefined}}} ->
            [];
        {ok, #document{value = #od_handle{metadata_schema = Schema}}} ->
            case handle_metadata_schema:format_to_path(Schema) of
                undefined ->
                    [];
                Path ->
                    MimeType = handle_metadata_schema:schema_to_content_type(Schema),
                    {DirectProfile, _OaiProfile} = handle_metadata_schema:schema_to_profiles(Schema),
                    OaiId  = <<"oai:", OzDomain/binary, ":", HandleId/binary>>,
                    OaiEnc = http_utils:url_encode(OaiId),
                    OaiUrl = <<OzUrl/binary, "/oai_pmh?verb=GetRecord&identifier=",
                               OaiEnc/binary, "&metadataPrefix=", Schema/binary>>,
                    DirectUrl = <<OzUrl/binary, "/share/", ShareId/binary,
                                  "/metadata/", Path/binary>>,
                    [
                        {<<"describedby">>, DirectUrl, MimeType, DirectProfile},
                        {<<"describedby">>, OaiUrl, <<"text/xml">>, undefined}
                    ]
            end;
        {error, _} ->
            []
    end.

%% @private
-spec build_content_describedby(file_id:file_guid()) -> [signposting_tuple()].
build_content_describedby(FileGuid) ->
    {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
    OzUrl = oneprovider:get_oz_url(),
    ContentUrl = <<OzUrl/binary, "/api/v3/onezone/shares/data/",
                   ObjectId/binary, "/content-manifest-jsonld">>,
    [{<<"describedby">>, ContentUrl, <<"application/ld+json">>}].


%%%===================================================================
%%% Internal — reverse anchors & helpers
%%%===================================================================

%% @private
-spec build_reverse_anchor_objects(binary(), [signposting_tuple()]) -> [map()].
build_reverse_anchor_objects(LandingUrl, SignData) ->
    DescribedByUrls = [Href || {<<"describedby">>, Href, _}    <- SignData]
                   ++ [Href || {<<"describedby">>, Href, _, _} <- SignData],
    ItemUrls        = [Href || {<<"item">>,        Href, _, _, _} <- SignData],
    LandingRef      = [#{<<"href">> => LandingUrl}],
    DescObjs = [#{<<"anchor">> => Url, <<"describes">>  => LandingRef}
                || Url <- DescribedByUrls],
    CollObjs = [#{<<"anchor">> => Url, <<"collection">> => LandingRef}
                || Url <- ItemUrls],
    DescObjs ++ CollObjs.


%% @private
%% Converts a signposting tuple to a {Rel, LinksetEntry} pair for JSON grouping.
-spec signposting_tuple_to_linkset_entry(signposting_tuple()) ->
    {binary(), map()}.
signposting_tuple_to_linkset_entry({Rel, Href}) ->
    {Rel, #{<<"href">> => Href}};
signposting_tuple_to_linkset_entry({Rel, Href, Mime}) ->
    {Rel, #{<<"href">> => Href, <<"type">> => Mime}};
signposting_tuple_to_linkset_entry({Rel, Href, Mime, undefined}) ->
    {Rel, #{<<"href">> => Href, <<"type">> => Mime}};
signposting_tuple_to_linkset_entry({Rel, Href, Mime, Profile}) ->
    {Rel, #{<<"href">> => Href, <<"type">> => Mime, <<"profile">> => Profile}};
signposting_tuple_to_linkset_entry({Rel, Href, Mime, undefined, undefined}) ->
    {Rel, #{<<"href">> => Href, <<"type">> => Mime}};
signposting_tuple_to_linkset_entry({Rel, Href, Mime, undefined, Title}) ->
    {Rel, #{<<"href">> => Href, <<"type">> => Mime, <<"title">> => Title}};
signposting_tuple_to_linkset_entry({Rel, Href, Mime, Profile, undefined}) ->
    {Rel, #{<<"href">> => Href, <<"type">> => Mime, <<"profile">> => Profile}};
signposting_tuple_to_linkset_entry({Rel, Href, Mime, Profile, Title}) ->
    {Rel, #{<<"href">> => Href, <<"type">> => Mime, <<"profile">> => Profile, <<"title">> => Title}}.
