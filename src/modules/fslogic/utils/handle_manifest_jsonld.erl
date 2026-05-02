%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Builds a JSON-LD content manifest for shared file resources
%%% using Schema.org vocabulary.
%%%
%%% Root directory of a share becomes schema:Dataset with
%%% schema:distribution (tar), schema:url (landing page) and
%%% schema:hasPart (direct children, one level).
%%%
%%% Nested directories become schema:Dataset with
%%% schema:distribution (tar) and schema:subjectOf (sub-manifest).
%%%
%%% Regular files become schema:MediaObject with MIME type,
%%% content URL and size.
%%%
%%% Directory manifests support paginated listing of children
%%% with a fixed page size (see {@link share_content_listing}).
%%% Pagination metadata is exposed using Hydra's
%%% hydra:PartialCollectionView under hydra:view.
%%% 
%%% PLEASE NOTE!!
%%% This should be treated as a dynamically generated fallback for files/directories.
%%% Firstly, we need to check jsonld metadata within the resource, and append it to this manifest.
%%% That is because we don't know proper terms for the resource, and we don't want to lose them by generating a generic manifest.
%%% @end
%%%-------------------------------------------------------------------
-module(handle_manifest_jsonld).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include_lib("ctool/include/logging.hrl").

-export([
    build_manifest/3
]).


%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc
%% Builds a JSON-LD manifest map for the given shared file.
%% Offset controls pagination of directory children (ignored for
%% regular files).
%% @end
%%--------------------------------------------------------------------
-spec build_manifest(session:id(), file_id:file_guid(), non_neg_integer()) ->
    {json_utils:json_map(), #{binary() => binary()}}.
build_manifest(SessionId, FileGuid, Offset) ->
    ReqAttrs = [guid, name, type, size, mtime, creation_time, parent_guid],
    {ok, FileAttr} = ?lfm_check(lfm:stat(SessionId, ?FILE_REF(FileGuid), ReqAttrs)),
    {ok, ObjectId} = file_id:guid_to_objectid(FileGuid),
    ShareId = file_id:guid_to_share_id(FileGuid),
    OzUrl = oneprovider:get_oz_url(),
    LandingUrl = <<OzUrl/binary, "/share/", ShareId/binary>>,
    OzDataPrefix = <<OzUrl/binary, "/api/v3/onezone/shares/data/">>,
    ResourceUrl = <<OzDataPrefix/binary, ObjectId/binary>>,
    DownloadUrl = <<ResourceUrl/binary, "/content">>,
    ManifestUrl = <<ResourceUrl/binary, "/content-manifest-jsonld">>,
    #file_attr{
        name = Name,
        type = FileType,
        size = Size,
        mtime = MTime,
        creation_time = CreationTime,
        parent_guid = ParentGuid
    } = FileAttr,
    Context = #{
        <<"schema">> => <<"https://schema.org/">>,
        <<"hydra">>  => <<"http://www.w3.org/ns/hydra/core#">>
    },
    Base = #{
        <<"@id">>                    => ResourceUrl,
        <<"schema:name">>            => Name,
        <<"schema:description">>     => <<"Shared resource: ", Name/binary>>,
        <<"schema:identifier">>      => ObjectId,
        <<"schema:dateModified">>    => format_timestamp(MTime),
        <<"schema:dateCreated">>     => format_timestamp(CreationTime),
        <<"schema:subjectOf">>       => #{
            <<"@id">>                   => ManifestUrl,
            <<"@type">>                 => <<"schema:CreativeWork">>,
            <<"schema:encodingFormat">> => <<"application/ld+json">>
        }
    },
    IsRoot = share_logic:is_share_root_file(FileGuid, ShareId),
    {DatasetObj, PaginationHeaders} = case FileType of
        ?REGULAR_FILE_TYPE ->
            {build_regular_file_manifest(Base, Name, Size, DownloadUrl), #{}};
        ?DIRECTORY_TYPE ->
            build_directory_manifest(SessionId, FileGuid, Base,
                OzDataPrefix, Size, DownloadUrl, IsRoot, LandingUrl,
                ParentGuid, ManifestUrl, Offset);
        _ ->
            {Base#{
                <<"@type">>              => file_type_to_schema(FileType),
                <<"schema:contentSize">> => format_size(Size),
                <<"schema:contentUrl">>  => DownloadUrl
            }, #{}}
    end,
    SelfDesc = #{
        <<"@id">>                   => ManifestUrl,
        <<"@type">>                 => <<"schema:CreativeWork">>,
        <<"schema:encodingFormat">> => <<"application/ld+json">>,
        <<"schema:about">>          => #{<<"@id">> => ResourceUrl}
    },
    {#{
        <<"@context">> => Context,
        <<"@graph">>   => [DatasetObj, SelfDesc]
    }, PaginationHeaders}.


%%%===================================================================
%%% Internal functions
%%%===================================================================

%% @private
-spec build_regular_file_manifest(
    json_utils:json_map(), file_meta:name(),
    non_neg_integer() | undefined, binary()
) -> json_utils:json_map().
build_regular_file_manifest(Base, Name, Size, DownloadUrl) ->
    {MimeType, MimeSubtype, _} = cow_mimetypes:all(Name),
    MediaType = <<MimeType/binary, "/", MimeSubtype/binary>>,
    Base#{
        <<"@type">>                 => <<"schema:MediaObject">>,
        <<"schema:contentUrl">>     => DownloadUrl,
        <<"schema:contentSize">>    => format_size(Size),
        <<"schema:encodingFormat">> => MediaType
    }.


%% @private
-spec build_directory_manifest(
    session:id(), file_id:file_guid(), json_utils:json_map(),
    binary(), non_neg_integer() | undefined, binary(), boolean(), binary(),
    file_id:file_guid() | undefined, binary(), non_neg_integer()
) -> {json_utils:json_map(), #{binary() => binary()}}.
build_directory_manifest(SessionId, FileGuid, Base,
                         OzDataPrefix, Size, DownloadUrl, IsRoot, LandingUrl,
                         ParentGuid, ManifestUrl, Offset) ->
    {Children, HasMore} = share_content_listing:list_children_page(
        SessionId, FileGuid, Offset, [guid, name, type, size]
    ),
    Parts = build_parts_shallow(Children, OzDataPrefix, maps:get(<<"@id">>, Base)),
    TarRepr = #{
        <<"@type">>                 => <<"schema:DataDownload">>,
        <<"schema:contentUrl">>     => DownloadUrl,
        <<"schema:encodingFormat">> => <<"application/x-tar">>,
        <<"schema:contentSize">>    => format_size(Size)
    },
    DirObj = case IsRoot of
        true ->
            %% Root - Dataset with distribution
            Base#{
                <<"@type">>               => [<<"schema:Dataset">>, <<"hydra:Collection">>],
                <<"schema:url">>           => LandingUrl,
                <<"schema:distribution">> => [TarRepr#{<<"@type">> => <<"schema:DataDownload">>}],
                <<"schema:hasPart">>      => Parts
            };
        false ->
            %% Nested directory - Collection with encoding and isPartOf
            NestedBase = Base#{
                <<"@type">>            => [<<"schema:Dataset">>, <<"hydra:Collection">>],
                <<"schema:distribution">>  => [TarRepr],
                <<"schema:hasPart">>   => Parts
            },
            maybe_add_is_part_of(NestedBase, ParentGuid, OzDataPrefix)
    end,
    DirObjWithView = maybe_add_hydra_view(DirObj, HasMore, ManifestUrl, Offset),
    Headers = share_content_listing:build_pagination_headers(HasMore, ManifestUrl, Offset),
    {DirObjWithView, Headers}.


%% @private
%% @doc Builds hasPart list from direct children.
%% Directories become schema:Collection, files become schema:DataDownload.
-spec build_parts_shallow([#file_attr{}], binary(), binary()) ->
    [json_utils:json_map()].
build_parts_shallow(Children, OzDataPrefix, ParentResourceUrl) ->
    lists:filtermap(
        fun(#file_attr{guid = CG, name = CN, type = CT, size = CS}) ->
            {ok, CId} = file_id:guid_to_objectid(CG),
            ChildResourceUrl = <<OzDataPrefix/binary, CId/binary>>,
            case CT of
                ?DIRECTORY_TYPE ->
                    SubManifestUrl = <<ChildResourceUrl/binary,
                                       "/content-manifest-jsonld">>,
                    ChildDownloadUrl = <<ChildResourceUrl/binary, "/content">>,
                    {true, #{
                        <<"@id">>                 => ChildResourceUrl,
                        <<"@type">>               => <<"schema:Dataset">>,
                        <<"schema:name">>         => CN,
                        <<"schema:description">>  => <<"Directory: ", CN/binary>>,
                        <<"schema:identifier">>   => CId,
                        <<"schema:isPartOf">>     => #{<<"@id">> => ParentResourceUrl},
                        <<"schema:subjectOf">>    => #{
                            <<"@id">>                   => SubManifestUrl,
                            <<"@type">>                 => <<"schema:CreativeWork">>,
                            <<"schema:encodingFormat">> => <<"application/ld+json">>
                        },
                        <<"schema:distribution">>     => #{
                            <<"@type">>                 => <<"schema:DataDownload">>,
                            <<"schema:contentUrl">>     => ChildDownloadUrl,
                            <<"schema:encodingFormat">> => <<"application/x-tar">>,
                            <<"schema:contentSize">>    => format_size(CS)
                        }
                    }};
                ?REGULAR_FILE_TYPE ->
                    CUrl = <<ChildResourceUrl/binary, "/content">>,
                    {MimeT, MimeS, _} = cow_mimetypes:all(CN),
                    MType = <<MimeT/binary, "/", MimeS/binary>>,
                    {true, #{
                        <<"@id">>                   => ChildResourceUrl,
                        <<"@type">>                 => <<"schema:MediaObject">>,
                        <<"schema:name">>           => CN,
                        <<"schema:identifier">>     => CId,
                        <<"schema:contentUrl">>     => CUrl,
                        <<"schema:contentSize">>    => format_size(CS),
                        <<"schema:encodingFormat">> => MType
                    }};
                _ ->
                    false
            end
        end,
        Children
    ).


%% @private
%% @doc Adds schema:isPartOf pointing to parent if ParentGuid is known.
-spec maybe_add_is_part_of(json_utils:json_map(),
    file_id:file_guid() | undefined, binary()) -> json_utils:json_map().
maybe_add_is_part_of(Map, undefined, _OzDataPrefix) ->
    Map;
maybe_add_is_part_of(Map, ParentGuid, OzDataPrefix) ->
    case file_id:guid_to_objectid(ParentGuid) of
        {ok, ParentObjectId} ->
            ParentUrl = <<OzDataPrefix/binary, ParentObjectId/binary>>,
            Map#{<<"schema:isPartOf">> => #{<<"@id">> => ParentUrl}};
        _ ->
            Map
    end.

%% @private
-spec format_timestamp(undefined | non_neg_integer()) -> null | binary().
format_timestamp(undefined) ->
    null;
format_timestamp(Timestamp) ->
    list_to_binary(calendar:system_time_to_rfc3339(Timestamp, [{unit, second}])).


%% @private
-spec format_size(undefined | non_neg_integer()) -> null | binary().
format_size(undefined) ->
    null;
format_size(Size) ->
    <<(integer_to_binary(Size))/binary, " B">>.


%% @private
%% @doc Adds Hydra pagination metadata (hydra:PartialCollectionView)
%% for the current directory page.  The view is always emitted for
%% directories so that every page carries its position in the
%% pagination sequence (first, previous, next).
-spec maybe_add_hydra_view(json_utils:json_map(), boolean(), binary(),
    non_neg_integer()) -> json_utils:json_map().
maybe_add_hydra_view(DirObj, HasMore, ManifestUrl, Offset) ->
    CurrentPageUrl = case Offset of
        0 -> ManifestUrl;
        _ ->
            <<ManifestUrl/binary, "?offset=", (integer_to_binary(Offset))/binary>>
    end,
    View0 = #{
        <<"@id">>         => CurrentPageUrl,
        <<"@type">>       => <<"hydra:PartialCollectionView">>,
        <<"hydra:first">> => #{<<"@id">> => ManifestUrl}
    },
    View1 = maybe_add_previous(View0, ManifestUrl, Offset),
    View2 = case HasMore of
        true ->
            NextUrl = share_content_listing:next_page_url(ManifestUrl, Offset),
            View1#{<<"hydra:next">> => #{<<"@id">> => NextUrl}};
        false ->
            View1
    end,
    DirObj#{<<"hydra:view">> => View2}.


%% @private
-spec maybe_add_previous(json_utils:json_map(), binary(), non_neg_integer()) ->
    json_utils:json_map().
maybe_add_previous(View, _ManifestUrl, 0) ->
    View;
maybe_add_previous(View, ManifestUrl, Offset) ->
    PrevUrl = share_content_listing:prev_page_url(ManifestUrl, Offset),
    View#{<<"hydra:previous">> => #{<<"@id">> => PrevUrl}}.


%% @private
-spec file_type_to_schema(onedata_file:type()) -> binary().
file_type_to_schema(?REGULAR_FILE_TYPE) -> <<"schema:MediaObject">>;
file_type_to_schema(?DIRECTORY_TYPE)    -> <<"schema:Dataset">>;
file_type_to_schema(_)                  -> <<"schema:DigitalDocument">>.
