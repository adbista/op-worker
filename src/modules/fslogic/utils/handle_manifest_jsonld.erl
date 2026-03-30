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
%%% The manifest follows Schema.org and Dublin Core Terms vocabularies,
%%% producing a document that describes the shared resource.
%%%
%%% For directories the top-level object is a schema:Dataset whose
%%% schema:distribution contains only the actual downloadable forms of
%%% the dataset (e.g. a tar archive).  The internal structure is
%%% described via schema:hasPart using schema:Collection for folders
%%% and schema:MediaObject for individual files (with contentUrl,
%%% contentSize and encodingFormat).
%%%
%%% @see https://schema.org/
%%% @see http://purl.org/dc/terms/
%%% @end
%%%-------------------------------------------------------------------
-module(handle_manifest_jsonld).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include_lib("ctool/include/logging.hrl").

-define(MANIFEST_MAX_CHILDREN, 100).

-export([
    build_manifest/2
]).


%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc
%% Builds a JSON-LD manifest map for the given shared file.
%%
%% For regular files the manifest is a schema:DataDownload.
%% For directories it produces a schema:Dataset with
%% schema:distribution containing only the tar download, and
%% schema:hasPart describing the content tree (schema:Collection
%% for folders, schema:MediaObject for files).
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
    DownloadUrl = <<OzDataPrefix/binary, ObjectId/binary, "/content">>,
    ManifestUrl = <<OzDataPrefix/binary, ObjectId/binary, "/content-manifest-jsonld">>,
    #file_attr{
        name = Name,
        type = FileType,
        size = Size,
        mtime = MTime,
        creation_time = CreationTime
    } = FileAttr,
    Context = #{
        <<"schema">>  => <<"https://schema.org/">>,
        <<"dcterms">> => <<"http://purl.org/dc/terms/">>
    },
    Base = #{
        <<"@id">>                 => LandingUrl,
        <<"schema:name">>         => Name,
        <<"dcterms:title">>       => Name,
        <<"schema:dateModified">> => format_timestamp(MTime),
        <<"schema:dateCreated">>  => format_timestamp(CreationTime),
        <<"dcterms:identifier">>  => ObjectId,
        <<"dcterms:modified">>    => format_timestamp(MTime),
        <<"dcterms:created">>     => format_timestamp(CreationTime)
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
        <<"schema:about">>          => #{<<"@id">> => LandingUrl}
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
    %% TarDist — the only real distribution: downloadable tar of the dataset
    TarDist = #{
        <<"@type">>                 => <<"schema:DataDownload">>,
        <<"schema:contentUrl">>     => DownloadUrl,
        <<"schema:encodingFormat">> => <<"application/x-tar">>,
        <<"schema:contentSize">>    => format_size(Size)
    },
    {ok, Children, _} = ?lfm_check(lfm:get_children_attrs(
        SessionId, ?FILE_REF(FileGuid),
        #{limit => ?MANIFEST_MAX_CHILDREN, tune_for_large_continuous_listing => false},
        [guid, name, type, size]
    )),
    Parts = build_parts(SessionId, Children, OzDataPrefix),
    Base#{
        <<"@type">>               => <<"schema:Dataset">>,
        <<"schema:distribution">> => [TarDist],
        <<"schema:hasPart">>      => Parts
    }.


%% @private
%% @doc
%% Builds a hierarchical hasPart list from children file attrs.
%%
%% Directories become schema:Collection with nested hasPart.
%% Regular files become schema:MediaObject with contentUrl,
%% contentSize and encodingFormat.
%% @end
-spec build_parts(session:id(), [#file_attr{}], binary()) ->
    [json_utils:json_map()].
build_parts(SessionId, Children, OzDataPrefix) ->
    lists:filtermap(
        fun(#file_attr{guid = CG, name = CN, type = CT, size = CS}) ->
            {ok, CId} = file_id:guid_to_objectid(CG),
            CUrl = <<OzDataPrefix/binary, CId/binary, "/content">>,
            case CT of
                ?DIRECTORY_TYPE ->
                    {ok, SubChildren, _} = ?lfm_check(lfm:get_children_attrs(
                        SessionId, ?FILE_REF(CG),
                        #{limit => ?MANIFEST_MAX_CHILDREN,
                          tune_for_large_continuous_listing => false},
                        [guid, name, type, size]
                    )),
                    SubParts = build_parts(SessionId, SubChildren, OzDataPrefix),
                    {true, #{
                        <<"@id">>                => <<OzDataPrefix/binary, CId/binary>>,
                        <<"@type">>              => <<"schema:Collection">>,
                        <<"schema:name">>        => CN,
                        <<"dcterms:identifier">> => CId,
                        <<"schema:hasPart">>     => SubParts
                    }};
                ?REGULAR_FILE_TYPE ->
                    {MimeT, MimeS, _} = cow_mimetypes:all(CN),
                    MType = <<MimeT/binary, "/", MimeS/binary>>,
                    {true, #{
                        <<"@id">>                   => <<OzDataPrefix/binary, CId/binary>>,
                        <<"@type">>                 => <<"schema:MediaObject">>,
                        <<"schema:name">>           => CN,
                        <<"dcterms:identifier">>    => CId,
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
