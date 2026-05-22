%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Implements FAIR Signposting for shared file resources.
%%%
%%% Metadata/landing URLs point to Onezone, content URLs point to
%%% this provider.
%%%
%%% Two modes based on whether the file is the share root or nested:
%%%
%%% Root linkset (anchor = /share/{ShareId}):
%%%   cite-as, type (Dataset + AboutPage), item (children),
%%%   describedby (Schema.org JSON-LD, RO-Crate JSON-LD, metadata XML, OAI-PMH),
%%%   reverse anchors (describes, collection, linkset).
%%%
%%% Child linkset (anchor = .../data/{ObjectId}/content):
%%%   item (children if dir), collection (root landing page),
%%%   describedby (own manifest-jsonld),
%%%   reverse anchors (collection, linkset).
%%%   No cite-as, type or share-level describedby.
%%%
%%% Also exports build_signposting_link_header/1 for the HTTP Link
%%% header pointing to the linkset endpoint (FAIR Level 2).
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


-export([
    build_linkset_json/5,
    build_signposting_link_header/1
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
%% Builds the full linkset JSON for a shared file resource.
%% Offset controls pagination of directory children (ignored for
%% regular files).
%% @end
%%--------------------------------------------------------------------
-spec build_linkset_json(session:id(), file_id:file_guid(),
    od_share:id(), od_handle:id() | undefined, non_neg_integer()) ->
    {json_utils:json_map(), #{binary() => binary()}}.
build_linkset_json(SessionId, FileGuid, ShareId, HandleId, Offset) ->
    OzUrl       = oneprovider:get_oz_url(),
    IsRoot      = share_logic:is_share_root_file(FileGuid, ShareId),
    AnchorUrl   = resolve_anchor_url(IsRoot, FileGuid, ShareId, OzUrl),
    RootLanding = <<OzUrl/binary, "/share/", ShareId/binary>>,
    {Items, HasMore} = build_all_items(SessionId, FileGuid, Offset),
    %% Standard=true mode is currently disabled.
    %% {Items, HasMore} = case Standard of
    %%     true -> {collect_all_descendants(SessionId, FileGuid), false};
    %%     false -> build_all_items(SessionId, FileGuid, Offset)
    %% end,
    SignData    = build_signposting_data(IsRoot, Offset, ShareId, HandleId, FileGuid, Items),

    Grouped = lists:foldl(fun(Tuple, Acc) ->
        {Rel, Entry} = signposting_tuple_to_linkset_entry(Tuple),
        maps:update_with(Rel, fun(L) -> L ++ [Entry] end, [Entry], Acc)
    end, #{}, SignData),

    AnchorObj = maps:merge(#{<<"anchor">> => AnchorUrl}, Grouped),
    ReverseObjs = build_reverse_anchor_objects(RootLanding, SignData),
    Body = #{<<"linkset">> => [AnchorObj | ReverseObjs]},
    {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
    BaseLinksetUrl = oz_share_data_url(ObjectId, <<"/linkset">>),
    Headers = share_content_listing:build_pagination_headers(HasMore, BaseLinksetUrl, Offset),
    {Body, Headers}.


%%--------------------------------------------------------------------
%% @doc
%% Returns the HTTP Link header value for FAIR Signposting Level 1+2.
%% Includes:
%%   - `linkset` relation pointing to the file's linkset endpoint (RFC 9264),
%%   - `collection` relation pointing to the share landing page.
%% The ShareId is extracted directly from the share-scoped FileGuid,
%% so no additional database lookups are required.
%% @end
%%--------------------------------------------------------------------
-spec build_signposting_link_header(file_id:file_guid()) -> binary().
build_signposting_link_header(FileGuid) ->
    {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
    LinksetUrl = oz_share_data_url(ObjectId, <<"/linkset">>),
    LinksetPart = <<"<", LinksetUrl/binary, ">; rel=\"linkset\"; type=\"application/linkset+json\"">>,
    ShareId = file_id:guid_to_share_id(FileGuid),
    OzUrl = oneprovider:get_oz_url(),
    CollectionUrl = <<OzUrl/binary, "/share/", ShareId/binary>>,
    CollectionPart = <<"<", CollectionUrl/binary, ">; rel=\"collection\"; type=\"text/html\"">>,
    <<LinksetPart/binary, ", ", CollectionPart/binary>>.


%%%===================================================================
%%% Internal - item builders
%%%===================================================================

%%--------------------------------------------------------------------
%% @private
%% @doc
%% Builds item maps for the linkset - direct children (one level).
%% For directories: one page of children. For files: the file itself.
%% Returns `{Items, HasMore}' for pagination support.
%% @end
%%--------------------------------------------------------------------
-spec build_all_items(session:id(), file_id:file_guid(), non_neg_integer()) ->
    {[json_utils:json_map()], boolean()}.
build_all_items(SessionId, FileGuid, Offset) ->
    {ok, FileAttr} = ?lfm_check(lfm:stat(SessionId, ?FILE_REF(FileGuid), [type, name])),
    case FileAttr#file_attr.type of
        ?DIRECTORY_TYPE ->
            collect_direct_children(SessionId, FileGuid, Offset);
        _ ->
            {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
            ContentUrl = oz_share_data_url(ObjectId, <<"/content">>),
            {MimeT, MimeS, _} = cow_mimetypes:all(FileAttr#file_attr.name),
            {[#{<<"href">> => ContentUrl,
               <<"type">> => <<MimeT/binary, "/", MimeS/binary>>,
               <<"title">> => FileAttr#file_attr.name}], false}
    end.


%% @private
%% @doc Collects item maps for one page of direct children of a directory.
-spec collect_direct_children(session:id(), file_id:file_guid(), non_neg_integer()) ->
    {[json_utils:json_map()], boolean()}.
collect_direct_children(SessionId, FileGuid, Offset) ->
    OzDataPrefix = oz_share_data_prefix(),
    {Children, HasMore} = share_content_listing:list_children_page(
        SessionId, FileGuid, Offset, [guid, name, type]
    ),
    Items = lists:filtermap(
        fun(#file_attr{guid = CG, name = CN, type = CT}) ->
            {ok, ChildId} = file_id:guid_to_objectid(CG),
            ChildUrl = <<OzDataPrefix/binary, ChildId/binary, "/content">>,
            case CT of
                ?DIRECTORY_TYPE ->
                    {true, #{<<"href">> => ChildUrl,
                             <<"type">> => <<"application/x-tar">>,
                             <<"title">> => CN}};
                ?REGULAR_FILE_TYPE ->
                    {MimeT, MimeS, _} = cow_mimetypes:all(CN),
                    {true, #{<<"href">> => ChildUrl,
                             <<"type">> => <<MimeT/binary, "/", MimeS/binary>>,
                             <<"title">> => CN}};
                _ ->
                    false
            end
        end, Children),
    {Items, HasMore}.


%% @private
%% @doc Recursively collects item maps for all descendants of a directory.
%% Used when ?standard=true to produce a flat list of all nested files.
%% NOW COMMENTED OUT! SHOULD NOT BE USED ON PRODUCTION, BUT CODE LEFT TO SHOW HOW IT WOULD WORK.
%%-spec collect_all_descendants(session:id(), file_id:file_guid()) ->
%%    [json_utils:json_map()].
%%collect_all_descendants(SessionId, FileGuid) ->
%%    {ok, FileAttr} = ?lfm_check(lfm:stat(SessionId, ?FILE_REF(FileGuid), [type, name])),
%%    case FileAttr#file_attr.type of
%%        ?DIRECTORY_TYPE ->
%%            collect_all_descendants_acc(SessionId, FileGuid, [], oz_share_data_prefix());
%%        _ ->
%%            {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
%%            ContentUrl = oz_share_data_url(ObjectId, <<"/content">>),
%%            {MimeT, MimeS, _} = cow_mimetypes:all(FileAttr#file_attr.name),
%%            [#{<<"href">> => ContentUrl,
%%               <<"type">> => <<MimeT/binary, "/", MimeS/binary>>,
%%               <<"title">> => FileAttr#file_attr.name}]
%%    end.
%%
%%%% @private
%%-spec collect_all_descendants_acc(session:id(), file_id:file_guid(),
%%    [json_utils:json_map()], binary()) -> [json_utils:json_map()].
%%collect_all_descendants_acc(SessionId, DirGuid, Acc, OzDataPrefix) ->
%%    {ok, Children, _Token} = ?lfm_check(lfm:get_children_attrs(
%%        SessionId, ?FILE_REF(DirGuid),
%%        #{offset => 0, limit => 16#FFFFFFFF, tune_for_large_continuous_listing => false},
%%        [guid, name, type]
%%    )),
%%    {NewItems, SubDirs} = lists:foldl(
%%        fun(#file_attr{guid = CG, name = CN, type = CT}, {Items, Dirs}) ->
%%            {ok, ChildId} = file_id:guid_to_objectid(CG),
%%            ChildUrl = <<OzDataPrefix/binary, ChildId/binary, "/content">>,
%%            case CT of
%%                ?DIRECTORY_TYPE ->
%%                    Item = #{<<"href">> => ChildUrl,
%%                             <<"type">> => <<"application/x-tar">>,
%%                             <<"title">> => CN},
%%                    {[Item | Items], [CG | Dirs]};
%%                ?REGULAR_FILE_TYPE ->
%%                    {MimeT, MimeS, _} = cow_mimetypes:all(CN),
%%                    Item = #{<<"href">> => ChildUrl,
%%                             <<"type">> => <<MimeT/binary, "/", MimeS/binary>>,
%%                             <<"title">> => CN},
%%                    {[Item | Items], Dirs};
%%                _ ->
%%                    {Items, Dirs}
%%            end
%%        end, {[], []}, Children),
%%    Acc2 = NewItems ++ Acc,
%%    lists:foldl(fun(SubDirGuid, A) ->
%%        collect_all_descendants_acc(SessionId, SubDirGuid, A, OzDataPrefix)
%%    end, Acc2, SubDirs).


%%%===================================================================
%%% Internal - signposting data builders
%%%===================================================================

%% @private
-spec build_signposting_data(boolean(), non_neg_integer(), od_share:id(),
    od_handle:id() | undefined, file_id:file_guid(),
    [json_utils:json_map()]) -> [signposting_tuple()].
build_signposting_data(true = _IsRoot, 0 = Offset, ShareId, HandleId, FileGuid, Items) ->
    %% Root, first page - full scholarly object metadata
    lists:flatten([
        build_cite_as_data(HandleId),
        build_type_data(),
        build_item_tuples(Items),
        build_describedby(ShareId, HandleId),
        build_content_describedby(FileGuid, Offset)
    ]);
build_signposting_data(false = _IsRoot, Offset, ShareId, _HandleId, FileGuid, Items) ->
    %% Child resource - items + collection pointing to share root
    lists:flatten([
        build_collection_data(ShareId),
        build_item_tuples(Items),
        build_content_describedby(FileGuid, Offset)
    ]);
build_signposting_data(true = _IsRoot, Offset, _ShareId, _HandleId, FileGuid, Items) ->
    %% Root continuation page (offset > 0) - items + own manifest-jsonld
    lists:flatten([
        build_item_tuples(Items),
        build_content_describedby(FileGuid, Offset)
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

%% @private
%% @doc Builds a collection relation pointing to the share root landing page.
-spec build_collection_data(od_share:id()) -> [signposting_tuple()].
build_collection_data(ShareId) ->
    OzUrl = oneprovider:get_oz_url(),
    RootLanding = <<OzUrl/binary, "/share/", ShareId/binary>>,
    [{<<"collection">>, RootLanding, <<"text/html">>}].

%% @private
%% @doc Converts item maps to signposting tuples.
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
        {ok, #document{value = #od_handle{
            metadata_schema = Schema,
            metadata = Metadata
        }}} when Schema =/= undefined, Metadata =/= undefined, Metadata =/= <<>> ->
            case {
                handle_metadata_schema:format_to_path(Schema),
                handle_metadata_schema:schema_to_oai_pmh_prefix(Schema)
            } of
                {undefined, _} ->
                    [];
                {_, undefined} ->
                    [];
                {Path, OaiPrefix} ->
                    MimeType = handle_metadata_schema:schema_to_content_type(Schema),
                    {DirectProfile, OaiProfile} = handle_metadata_schema:schema_to_profiles(Schema),
                    OaiId  = <<"oai:", OzDomain/binary, ":", HandleId/binary>>,
                    OaiEnc = http_utils:url_encode(OaiId),
                    OaiUrl = <<OzUrl/binary, "/oai_pmh?verb=GetRecord&identifier=",
                               OaiEnc/binary, "&metadataPrefix=", OaiPrefix/binary>>,
                    DirectUrl = <<OzUrl/binary, "/share/", ShareId/binary,
                                  "/metadata/", Path/binary>>,
                    RoCrateUrl = <<OzUrl/binary, "/share/", ShareId/binary, "/ro-crate-metadata.json">>,
                    [
                        {<<"describedby">>, RoCrateUrl, <<"application/ld+json">>, <<"https://w3id.org/ro/crate">>},
                        {<<"describedby">>, DirectUrl, MimeType, DirectProfile},
                        {<<"describedby">>, OaiUrl, <<"text/xml">>, OaiProfile}
                    ]
            end;
        {ok, _} ->
            [];
        {error, _} ->
            []
    end.


%% @private
-spec build_content_describedby(file_id:file_guid(), non_neg_integer()) -> [signposting_tuple()].
build_content_describedby(FileGuid, Offset) ->
    {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
    BaseUrl = oz_share_data_url(ObjectId, <<"/manifest-jsonld">>),
    ContentUrl = case Offset of
        0 -> BaseUrl;
        _ ->
            OffsetBin = integer_to_binary(Offset),
            <<BaseUrl/binary, "?offset=", OffsetBin/binary>>
    end,
    [{<<"describedby">>, ContentUrl, <<"application/ld+json">>}].



%%%===================================================================
%%% Internal - reverse anchors & helpers
%%%===================================================================

%% @private
%% @doc Builds reverse anchor objects for bidirectional navigation.
%% Collection always points to the root landing page.
-spec build_reverse_anchor_objects(binary(), [signposting_tuple()]) -> [map()].
build_reverse_anchor_objects(RootLandingUrl, SignData) ->
    %% Metadata resources: describes (only present in root linksets)
    DescribedByUrls = [Href || {<<"describedby">>, Href, _}    <- SignData]
                   ++ [Href || {<<"describedby">>, Href, _, _} <- SignData],
    LandingRef      = [#{<<"href">> => RootLandingUrl}],
    DescObjs = [#{<<"anchor">> => Url, <<"describes">>  => LandingRef}
                || Url <- DescribedByUrls],

    %% Content resources: collection (root landing page)
    %%                    + linkset (directory items only)
    ItemTuples = [{Href, Type} || {<<"item">>, Href, Type, _, _} <- SignData],
    RootLandingRef = [#{<<"href">> => RootLandingUrl, <<"type">> => <<"text/html">>}],
    ItemObjs = lists:map(fun({Href, Type}) ->
        BaseObj = #{<<"anchor">> => Href,
                    <<"collection">> => RootLandingRef},
        case Type of
            <<"application/x-tar">> ->
                %% Directory child - also advertise its own linkset
                LinksetUrl = content_url_to_linkset_url(Href),
                BaseObj#{<<"linkset">> => [#{<<"href">> => LinksetUrl,
                                             <<"type">> => <<"application/linkset+json">>}]};
            _ ->
                BaseObj
        end
    end, ItemTuples),
    DescObjs ++ ItemObjs.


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


%% @private
%% @doc Returns the anchor URL: landing page for root, data URL for nested.
-spec resolve_anchor_url(boolean(), file_id:file_guid(), od_share:id(), binary()) -> binary().
resolve_anchor_url(true = _IsRoot, _FileGuid, ShareId, OzUrl) ->
    <<OzUrl/binary, "/share/", ShareId/binary>>;
resolve_anchor_url(false = _IsRoot, FileGuid, _ShareId, _OzUrl) ->
    {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
    oz_share_data_url(ObjectId, <<"/content">>).

%% @private
%% @doc Returns the OZ share data API prefix.
-spec oz_share_data_prefix() -> binary().
oz_share_data_prefix() ->
    OzUrl = oneprovider:get_oz_url(),
    <<OzUrl/binary, "/api/v3/onezone/shares/data/">>.

%% @private
%% @doc Builds a full OZ share data URL for the given ObjectId and suffix.
-spec oz_share_data_url(binary(), binary()) -> binary().
oz_share_data_url(ObjectId, Suffix) ->
    Prefix = oz_share_data_prefix(),
    <<Prefix/binary, ObjectId/binary, Suffix/binary>>.

%% @private
%% @doc Replaces trailing /content with /linkset in a content URL.
-spec content_url_to_linkset_url(binary()) -> binary().
content_url_to_linkset_url(ContentUrl) ->
    SuffixLen = byte_size(<<"/content">>),
    BaseLen   = byte_size(ContentUrl) - SuffixLen,
    <<Base:BaseLen/binary, "/content">> = ContentUrl,
    <<Base/binary, "/linkset">>.
