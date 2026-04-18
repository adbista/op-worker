%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Shared helper for paginated listing of directory children in
%%% share contexts (used by handle_manifest_jsonld and handle_signposting).
%%%
%%% Uses a fixed server-side page size ({@link page_limit/0}).
%%% The client controls only the offset; the limit is not configurable.
%%% @end
%%%-------------------------------------------------------------------
-module(share_content_listing).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include_lib("ctool/include/logging.hrl").

-export([
    list_children_page/4,
    page_limit/0,
    next_page_url/2,
    prev_page_url/2,
    build_pagination_headers/3
]).

%% Fixed page size — not configurable by the client.
%% TODO - change it to be 1000 on Production
-define(LISTING_LIMIT, 1000).


%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc
%% Returns the fixed page size used for all share content listings.
%% @end
%%--------------------------------------------------------------------
-spec page_limit() -> pos_integer().
page_limit() -> ?LISTING_LIMIT.


%%--------------------------------------------------------------------
%% @doc
%% Lists one page of children for a directory at the given Offset.
%% Returns `{Children, HasMore}' where Children contains at most
%% `page_limit()' entries and HasMore indicates whether more pages
%% exist.
%% @end
%%--------------------------------------------------------------------
-spec list_children_page(session:id(), file_id:file_guid(),
    non_neg_integer(), [onedata_file:attr_name()]) ->
    {[#file_attr{}], boolean()}.
list_children_page(SessionId, FileGuid, Offset, ReqAttrs) ->
    FetchLimit = ?LISTING_LIMIT + 1,
    {ok, AllChildren, _Token} = ?lfm_check(lfm:get_children_attrs(
        SessionId, ?FILE_REF(FileGuid),
        #{
            offset => Offset,
            limit => FetchLimit,
            tune_for_large_continuous_listing => false
        },
        ReqAttrs
    )),
    HasMore = length(AllChildren) > ?LISTING_LIMIT,
    Children = case HasMore of
        true -> lists:sublist(AllChildren, ?LISTING_LIMIT);
        false -> AllChildren
    end,
    {Children, HasMore}.


%%--------------------------------------------------------------------
%% @doc
%% Builds the URL for the next page given the base endpoint URL
%% and the current offset.
%% @end
%%--------------------------------------------------------------------
-spec next_page_url(binary(), non_neg_integer()) -> binary().
next_page_url(BaseUrl, CurrentOffset) ->
    NextOffset = CurrentOffset + ?LISTING_LIMIT,
    <<BaseUrl/binary, "?offset=", (integer_to_binary(NextOffset))/binary>>.


%%--------------------------------------------------------------------
%% @doc
%% Builds the URL for the previous page given the base endpoint URL
%% and the current offset.  Returns the bare BaseUrl (no query string)
%% when the previous page starts at offset 0.
%% @end
%%--------------------------------------------------------------------
-spec prev_page_url(binary(), non_neg_integer()) -> binary().
prev_page_url(BaseUrl, CurrentOffset) ->
    PrevOffset = max(0, CurrentOffset - ?LISTING_LIMIT),
    case PrevOffset of
        0 -> BaseUrl;
        _ -> <<BaseUrl/binary, "?offset=", (integer_to_binary(PrevOffset))/binary>>
    end.


%%--------------------------------------------------------------------
%% @doc
%% Builds an HTTP headers map containing a `Link' header with
%% RFC 8288 pagination relations (first, prev, next).
%% Returns an empty map when there is nothing to paginate
%% (first page with no continuation).
%% @end
%%--------------------------------------------------------------------
-spec build_pagination_headers(boolean(), binary(), non_neg_integer()) ->
    #{binary() => binary()}.
build_pagination_headers(HasMore, BaseUrl, Offset) ->
    Links0 = case Offset > 0 of
        true ->
            PrevUrl = prev_page_url(BaseUrl, Offset),
            [
                <<"<", BaseUrl/binary, ">; rel=\"first\"">>,
                <<"<", PrevUrl/binary, ">; rel=\"prev\"">>
            ];
        false ->
            []
    end,
    Links1 = case HasMore of
        true ->
            NextUrl = next_page_url(BaseUrl, Offset),
            Links0 ++ [<<"<", NextUrl/binary, ">; rel=\"next\"">>];
        false ->
            Links0
    end,
    case Links1 of
        [] -> #{};
        _  -> #{<<"link">> => iolist_to_binary(lists:join(<<", ">>, Links1))}
    end.
