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
%%% The manifest follows Schema.org and DCAT vocabularies, producing a
%%% document that describes the file (or directory) together with its
%%% children / distributions.  All content URLs are routed through
%%% Onezone's share-data redirector so that provider failover works
%%% transparently.
%%%
%%% @see https://schema.org/
%%% @see https://www.w3.org/ns/dcat
%%% @end
%%%-------------------------------------------------------------------
-module(handle_manifest_jsonld).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/fslogic/data_distribution.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include("proto/oneclient/fuse_messages.hrl").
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
%% For regular files the manifest includes DCAT distributions
%% (per-provider) with download URLs.  For directories it lists up to
%% {@link ?MANIFEST_MAX_CHILDREN} child parts with size, type and URL.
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
    #file_attr{
        name = Name,
        type = FileType,
        size = Size,
        mtime = MTime,
        creation_time = CreationTime
    } = FileAttr,
    BaseContext = #{
        <<"schema">>   => <<"https://schema.org/">>,
        <<"dcterms">>  => <<"http://purl.org/dc/terms/">>
    },
    Base = #{
        <<"@type">>            => file_type_to_schema(FileType),
        <<"@id">>              => LandingUrl,
        <<"schema:name">>         => Name,
        <<"dcterms:title">>       => Name,
        <<"schema:contentSize">>  => utils:undefined_to_null(Size),
        <<"schema:contentUrl">>   => DownloadUrl,
        <<"schema:dateModified">> => format_timestamp(MTime),
        <<"schema:dateCreated">>  => format_timestamp(CreationTime),
        <<"dcterms:identifier">>  => ObjectId,
        <<"dcterms:modified">>    => format_timestamp(MTime),
        <<"dcterms:created">>     => format_timestamp(CreationTime)
    },
    case FileType of
        ?REGULAR_FILE_TYPE ->
            build_regular_file_manifest(SessionId, FileGuid, Base, BaseContext,
                OzDataPrefix, ObjectId, Name, DownloadUrl);
        ?DIRECTORY_TYPE ->
            build_directory_manifest(SessionId, FileGuid, Base, BaseContext,
                OzDataPrefix);
        _ ->
            Base#{<<"@context">> => BaseContext}
    end.


%%%===================================================================
%%% Internal functions
%%%===================================================================

%% @private
-spec build_regular_file_manifest(
    session:id(), file_id:file_guid(), json_utils:json_map(),
    json_utils:json_map(), binary(), file_id:objectid(),
    file_meta:name(), binary()
) -> json_utils:json_map().
build_regular_file_manifest(SessionId, FileGuid, Base, BaseContext,
                            OzDataPrefix, ObjectId, Name, DownloadUrl) ->
    DistResult = mi_file_metadata:gather_distribution(SessionId, ?FILE_REF(FileGuid)),
    Dists = build_distributions(DistResult, OzDataPrefix, ObjectId, Name),
    {MimeType, MimeSubtype, _} = cow_mimetypes:all(Name),
    EncodingFormat = <<MimeType/binary, "/", MimeSubtype/binary>>,
    Context = BaseContext#{<<"dcat">> => <<"http://www.w3.org/ns/dcat#">>},
    Base#{
        <<"@context">>              => Context,
        <<"schema:encodingFormat">> => EncodingFormat,
        <<"dcat:downloadURL">>      => DownloadUrl,
        <<"dcat:distribution">>     => Dists
    }.


%% @private
-spec build_directory_manifest(
    session:id(), file_id:file_guid(), json_utils:json_map(),
    json_utils:json_map(), binary()
) -> json_utils:json_map().
build_directory_manifest(SessionId, FileGuid, Base, BaseContext, OzDataPrefix) ->
    {ok, Children, _} = ?lfm_check(lfm:get_children_attrs(
        SessionId, ?FILE_REF(FileGuid),
        #{limit => ?MANIFEST_MAX_CHILDREN, tune_for_large_continuous_listing => false},
        [guid, name, type, size]
    )),
    Parts = lists:map(fun(#file_attr{guid = CG, name = CN, type = CT, size = CS}) ->
        build_child_part(SessionId, CG, CN, CT, CS, OzDataPrefix)
    end, Children),
    Base#{<<"@context">> => BaseContext, <<"schema:hasPart">> => Parts}.


%% @private
%% @doc
%% Builds a single hasPart entry. For files — includes encodingFormat.
%% For subdirectories — recursively includes nested hasPart with their
%% children, preserving the real directory hierarchy.
%% @end
-spec build_child_part(session:id(), file_id:file_guid(), file_meta:name(),
    onedata_file:type(), non_neg_integer() | undefined, binary()
) -> json_utils:json_map().
build_child_part(SessionId, ChildGuid, Name, Type, Size, OzDataPrefix) ->
    {ok, ChildId} = file_id:guid_to_objectid(ChildGuid),
    ChildUrl = <<OzDataPrefix/binary, ChildId/binary, "/content">>,
    ChildBase = #{
        <<"@type">>            => file_type_to_schema(Type),
        <<"schema:name">>         => Name,
        <<"dcterms:identifier">>  => ChildId,
        <<"schema:contentSize">>  => utils:undefined_to_null(Size),
        <<"schema:contentUrl">>   => ChildUrl
    },
    case Type of
        ?DIRECTORY_TYPE ->
            {ok, SubChildren, _} = ?lfm_check(lfm:get_children_attrs(
                SessionId, ?FILE_REF(ChildGuid),
                #{limit => ?MANIFEST_MAX_CHILDREN, tune_for_large_continuous_listing => false},
                [guid, name, type, size]
            )),
            SubParts = lists:map(fun(#file_attr{guid = SG, name = SN, type = ST, size = SS}) ->
                build_child_part(SessionId, SG, SN, ST, SS, OzDataPrefix)
            end, SubChildren),
            ChildBase#{
                <<"schema:encodingFormat">> => <<"application/x-tar">>,
                <<"schema:hasPart">> => SubParts
            };
        _ ->
            {MimeT, MimeS, _} = cow_mimetypes:all(Name),
            ChildBase#{
                <<"schema:encodingFormat">> => <<MimeT/binary, "/", MimeS/binary>>
            }
    end.


%% @private
-spec build_distributions(
    data_distribution:get_result(), binary(), file_id:objectid(), file_meta:name()
) -> [json_utils:json_map()].
build_distributions(#data_distribution_gather_result{
    distribution = #reg_distribution_gather_result{
        distribution_per_provider = FileBlocksPerProvider
    }
}, OzDataPrefix, ObjectId, Name) ->
    {MimeT, MimeS, _} = cow_mimetypes:all(Name),
    EncodingFmt = <<MimeT/binary, "/", MimeS/binary>>,
    DistDownloadUrl = <<OzDataPrefix/binary, ObjectId/binary, "/content">>,
    maps:fold(fun
        (ProviderId, #provider_reg_distribution_get_result{
            virtual_size = VirtualSize,
            blocks_per_storage = BlocksPerStorage
        }, Acc) ->
            PhysicalSize = maps:fold(fun(_StorageId, Blocks, AccSize) ->
                lists:foldl(fun(#file_block{size = Len}, S) -> S + Len end, AccSize, Blocks)
            end, 0, BlocksPerStorage),
            Dist = #{
                <<"@type">>              => <<"dcat:Distribution">>,
                <<"dcterms:title">>      => ProviderId,
                <<"dcat:byteSize">>      => VirtualSize,
                <<"physicalSize">>        => PhysicalSize,
                <<"dcat:downloadURL">>   => DistDownloadUrl,
                <<"schema:encodingFormat">> => EncodingFmt
            },
            [Dist | Acc];
        (_ProviderId, {error, _}, Acc) ->
            Acc
    end, [], FileBlocksPerProvider);
build_distributions(_, _, _, _) ->
    [].


%% @private
-spec format_timestamp(undefined | non_neg_integer()) -> null | binary().
format_timestamp(undefined) ->
    null;
format_timestamp(Timestamp) ->
    list_to_binary(calendar:system_time_to_rfc3339(Timestamp, [{unit, second}])).


%% @private
-spec file_type_to_schema(onedata_file:type()) -> binary().
file_type_to_schema(?REGULAR_FILE_TYPE) -> <<"schema:MediaObject">>;
file_type_to_schema(?DIRECTORY_TYPE)    -> <<"schema:Dataset">>;
file_type_to_schema(_)                  -> <<"schema:DigitalDocument">>.
