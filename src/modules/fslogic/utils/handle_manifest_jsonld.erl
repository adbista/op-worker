%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Builds a JSON-LD content manifest for shared file resources.
%%%
%%% The manifest follows Schema.org vocabulary, producing a document
%%% that describes the shared resource.
%%%
%%% For directories the top-level object is a schema:Dataset whose
%%% schema:distribution contains only the actual downloadable forms of
%%% the dataset (e.g. a tar archive).  The internal structure is
%%% described via schema:hasPart - only direct children are listed
%%% (one level).  Subdirectories appear as schema:Dataset entries
%%% with a schema:url pointing to their own sub-manifest endpoint,
%%% allowing crawlers to discover the full tree incrementally.
%%% @end
%%%-------------------------------------------------------------------
-module(handle_manifest_jsonld).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include_lib("ctool/include/logging.hrl").

-export([
    build_manifest/2
]).


%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc
%% Builds a JSON-LD manifest map for the given shared file.
%% @end
%%--------------------------------------------------------------------
-spec build_manifest(session:id(), file_id:file_guid()) -> json_utils:json_map().
build_manifest(SessionId, FileGuid) ->
    ReqAttrs = [guid, name, type, size, mtime, creation_time],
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
        creation_time = CreationTime
    } = FileAttr,
    Context = #{
        <<"schema">> => <<"https://schema.org/">>
    },
    Base = #{
        <<"@id">>                    => ResourceUrl,
        <<"schema:url">>             => LandingUrl,
        <<"schema:name">>            => Name,
        <<"schema:description">>     => <<"Shared resource: ", Name/binary>>,
        <<"schema:identifier">>      => ObjectId,
        <<"schema:dateModified">>    => format_timestamp(MTime),
        <<"schema:dateCreated">>     => format_timestamp(CreationTime),
        <<"schema:subjectOf">>       => #{<<"@id">> => ManifestUrl}
    },
    DatasetObj = case FileType of
        ?REGULAR_FILE_TYPE ->
            build_regular_file_manifest(Base, Name, Size, DownloadUrl);
        ?DIRECTORY_TYPE ->
            build_directory_manifest(SessionId, FileGuid, Base,
                OzDataPrefix, Size, DownloadUrl);
        _ ->
            Base#{
                <<"@type">>              => file_type_to_schema(FileType),
                <<"schema:contentSize">> => format_size(Size),
                <<"schema:contentUrl">>  => DownloadUrl
            }
    end,
    SelfDesc = #{
        <<"@id">>                   => ManifestUrl,
        <<"@type">>                 => <<"schema:CreativeWork">>,
        <<"schema:encodingFormat">> => <<"application/ld+json">>,
        <<"schema:about">>          => #{<<"@id">> => ResourceUrl}
    },
    #{
        <<"@context">> => Context,
        <<"@graph">>   => [DatasetObj, SelfDesc]
    }.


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
        <<"@type">>                 => <<"schema:DataDownload">>,
        <<"schema:contentUrl">>     => DownloadUrl,
        <<"schema:contentSize">>    => format_size(Size),
        <<"schema:encodingFormat">> => MediaType
    }.


%% @private
-spec build_directory_manifest(
    session:id(), file_id:file_guid(), json_utils:json_map(),
    binary(), non_neg_integer() | undefined, binary()
) -> json_utils:json_map().
build_directory_manifest(SessionId, FileGuid, Base,
                         OzDataPrefix, Size, DownloadUrl) ->
    %% downloadable tar of the dataset
    TarDist = #{
        <<"@type">>                 => <<"schema:DataDownload">>,
        <<"schema:contentUrl">>     => DownloadUrl,
        <<"schema:encodingFormat">> => <<"application/x-tar">>,
        <<"schema:contentSize">>    => format_size(Size)
    },
    {ok, Children, _} = ?lfm_check(lfm:get_children_attrs(
        SessionId, ?FILE_REF(FileGuid),
        #{tune_for_large_continuous_listing => false},
        [guid, name, type, size]
    )),
    Parts = build_parts_shallow(Children, OzDataPrefix),
    Base#{
        <<"@type">>               => <<"schema:Dataset">>,
        <<"schema:distribution">> => [TarDist],
        <<"schema:hasPart">>      => Parts
    }.


%% @private
%% @doc
%% Builds a shallow hasPart list from direct children file attrs.
%%
%% Subdirectories become `schema:Dataset` with `schema:subjectOf`
%% linking to their own sub-manifest and `schema:distribution`
%% with a TAR download.
%% Regular files become `schema:DataDownload` with contentUrl,
%% contentSize and encodingFormat.
%% @end
-spec build_parts_shallow([#file_attr{}], binary()) ->
    [json_utils:json_map()].
build_parts_shallow(Children, OzDataPrefix) ->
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
                        <<"schema:description">>  => <<"Subset: ", CN/binary>>,
                        <<"schema:identifier">>   => CId,
                        <<"schema:subjectOf">>    => #{<<"@id">> => SubManifestUrl},
                        <<"schema:distribution">> => [#{
                            <<"@type">>                 => <<"schema:DataDownload">>,
                            <<"schema:contentUrl">>     => ChildDownloadUrl,
                            <<"schema:encodingFormat">> => <<"application/x-tar">>,
                            <<"schema:contentSize">>    => format_size(CS)
                        }]
                    }};
                ?REGULAR_FILE_TYPE ->
                    CUrl = <<ChildResourceUrl/binary, "/content">>,
                    {MimeT, MimeS, _} = cow_mimetypes:all(CN),
                    MType = <<MimeT/binary, "/", MimeS/binary>>,
                    {true, #{
                        <<"@id">>                   => ChildResourceUrl,
                        <<"@type">>                 => <<"schema:DataDownload">>,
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
    integer_to_binary(Size).


%% @private
-spec file_type_to_schema(onedata_file:type()) -> binary().
file_type_to_schema(?REGULAR_FILE_TYPE) -> <<"schema:MediaObject">>;
file_type_to_schema(?DIRECTORY_TYPE)    -> <<"schema:Collection">>;
file_type_to_schema(_)                  -> <<"schema:DigitalDocument">>.
