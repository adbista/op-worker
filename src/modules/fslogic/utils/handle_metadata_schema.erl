%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Utilities for mapping handle metadata schemas to HTTP-level
%%% representations used by share signposting and metadata endpoints:
%%%   - URL path segment  (/share/:id/metadata/:format)
%%%   - MIME Content-Type
%%%   - Signposting profile URI
%%% @end
%%%-------------------------------------------------------------------
-module(handle_metadata_schema).
-author("Adam Bista").

-export([
    format_to_path/1,
    schema_to_content_type/1,
    schema_to_profiles/1,
    schema_to_oai_pmh_prefix/1
]).

%% Canonical representation after stripping oai_ prefix aliases.
-type normalized() :: dc | datacite | edm | openaire.
-export_type([normalized/0]).

%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc
%% Maps a metadata schema binary to the URL path segment used in
%% /share/:id/metadata/:format endpoints on Onezone.
%% Returns undefined for unrecognized schemas.
%% @end
%%--------------------------------------------------------------------
-spec format_to_path(binary()) -> binary() | undefined.
format_to_path(Schema) ->
    case normalize(Schema) of
        dc       -> <<"dc">>;
        datacite -> <<"datacite">>;
        edm      -> <<"edm">>;
        openaire -> <<"openaire">>;
        undefined -> undefined
    end.

%%--------------------------------------------------------------------
%% @doc
%% Returns the MIME Content-Type for a metadata schema.
%% EDM uses RDF/XML, DataCite has its own vendor type, others use XML.
%% Returns undefined for unrecognized schemas.
%% @end
%%--------------------------------------------------------------------
-spec schema_to_content_type(binary()) -> binary() | undefined.
schema_to_content_type(Schema) ->
    case normalize(Schema) of
        dc       -> <<"application/xml">>;
        datacite -> <<"application/vnd.datacite.datacite+xml">>;
        edm      -> <<"application/rdf+xml">>;
        openaire -> <<"application/xml">>;
        undefined -> undefined
    end.

%%--------------------------------------------------------------------
%% @doc
%% Returns {DirectProfile, OaiProfile} — signposting "profile" URIs
%% for the /share/:id/metadata/:format and OAI-PMH describedby links.
%% Dublin Core has distinct profiles for the two endpoints; others
%% share one.
%% @end
%%--------------------------------------------------------------------
-spec schema_to_profiles(binary()) ->
    {binary() | undefined, binary() | undefined}.
schema_to_profiles(Schema) ->
    case normalize(Schema) of
        dc ->
            %% source: https://www.openarchives.org/OAI/2.0/oai_dc.xsd
            {<<"http://purl.org/dc/elements/1.1/">>,
             <<"http://www.openarchives.org/OAI/2.0/oai_dc/">>};
        datacite ->
            %% source: https://schema.datacite.org/meta/kernel-4/metadata.xsd
            P = <<"http://datacite.org/schema/kernel-4">>,
            {P, P};
        openaire ->
            %% source: https://www.openaire.eu/schema/repo-lit/4.0/oaire.xsd
            P = <<"http://namespace.openaire.eu/schema/oaire/">>,
            {P, P};
        edm ->
            %% source: https://pro.europeana.eu/files/Europeana_Professional/Share_your_data/Technical_requirements/EDM_Documentation/EDM_Definition_v5.2.7_042016.pdf
            P = <<"http://www.europeana.eu/schemas/edm/">>,
            {P, P};
        undefined ->
            {undefined, undefined}
    end.

%%--------------------------------------------------------------------
%% @doc
%% Returns a supported OAI-PMH metadataPrefix for a metadata schema.
%% Used to build signposting links that point to OAI-PMH GetRecord.
%% Returns undefined for unrecognized schemas.
%% @end
%%--------------------------------------------------------------------
-spec schema_to_oai_pmh_prefix(binary()) -> binary() | undefined.
schema_to_oai_pmh_prefix(Schema) ->
    case normalize(Schema) of
        dc -> <<"oai_dc">>;
        datacite -> <<"oai_datacite">>;
        openaire -> <<"oai_openaire">>;
        edm -> <<"edm">>;
        undefined -> undefined
    end.

%%%===================================================================
%%% Internal functions
%%%===================================================================

%%--------------------------------------------------------------------
%% @private
%% @doc
%% Single source of truth for schema identity. Maps every known binary
%% to a canonical atom, regardless of whether it came from:
%%   - the DB (metadataSchema field):  oai_dc | oai_datacite | oai_openaire | edm
%%   - OAI-PMH prefix: oai_dc | oai_datacite | datacite | oai_openaire | edm
%% @end
%%--------------------------------------------------------------------
-spec normalize(binary()) -> normalized() | undefined.
normalize(<<"oai_dc">>)       -> dc;
normalize(<<"dc">>)           -> dc;
normalize(<<"oai_datacite">>) -> datacite;
normalize(<<"datacite">>)     -> datacite;
normalize(<<"edm">>)          -> edm;
normalize(<<"oai_openaire">>) -> openaire;
normalize(<<"openaire">>)     -> openaire;
normalize(_)                  -> undefined.
