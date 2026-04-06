%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Intermediate Metadata Object (IMO) record definition.
%%%
%%% This record represents a normalized cross-schema core metadata view.
%%% It preserves commonly mappable properties across DC, DataCite, OpenAIRE,
%%% and EDM, while schema-specific structures that cannot be losslessly
%%% flattened are stored in dedicated sub-records (e.g. digital_representations
%%% for EDM WebResources, geo_locations for DataCite coordinates).
%%%
%%% The parsers (one per schema) populate the fields they know about.
%%% The converters downstream consume this record.
%%% @end
%%%-------------------------------------------------------------------

-ifndef(IMO_HRL).
-define(IMO_HRL, 1).

%%%===================================================================
%%% Shared value type
%%%===================================================================

%% A semantically annotated value - replaces bare binary() in fields
%% where the source schema may carry a URI, language tag, or scheme
%% alongside the textual value (e.g. dc:language rdf:resource="...",
%% DataCite subject with schemeURI/valueURI).
-record(imo_term, {
    value = undefined :: undefined | binary(),
    uri = undefined :: undefined | binary(),
    lang = undefined :: undefined | binary(),
    scheme = undefined :: undefined | binary()
}).

%%%===================================================================
%%% Sub-records
%%%===================================================================

-record(imo_identifier, {
    value :: binary(),
    type = undefined :: undefined | binary(),
    is_primary = false :: boolean()
}).

-record(imo_title, {
    value :: binary(),
    lang = undefined :: undefined | binary(),
    %% DataCite titleType: AlternativeTitle | Subtitle | TranslatedTitle | Other
    title_type = undefined :: undefined | binary()
}).


%% A single name-identifier attached to an agent.
%% DataCite allows 0..N nameIdentifier elements per creator/contributor.
%%   <nameIdentifier nameIdentifierScheme="ORCID"
%%                   schemeURI="https://orcid.org">
%%     https://orcid.org/0000-0002-1825-0097
%%   </nameIdentifier>
-record(imo_agent_identifier, {
    value :: binary(),
    scheme = undefined :: undefined | binary(),
    scheme_uri = undefined :: undefined | binary()
}).

%% A single affiliation attached to an agent.
%% DataCite 4.x allows 0..N affiliation elements, each optionally
%% carrying its own identifier and scheme.
%%   <affiliation affiliationIdentifier="https://ror.org/04m7fg108"
%%                affiliationIdentifierScheme="ROR"
%%                schemeURI="https://ror.org">
%%     AGH University of Krakow
%%   </affiliation>
-record(imo_affiliation, {
    name :: binary(),
    identifier = undefined :: undefined | binary(),
    identifier_scheme = undefined :: undefined | binary(),
    scheme_uri = undefined :: undefined | binary() 
}).

%% Agent: creator, contributor, or publisher.
%%
%% Supports multiple identifiers and affiliations per agent (DataCite 4.x).
%% In DC/EDM the agent is typically just a name; in DataCite/OpenAIRE it
%% can carry structured sub-elements.
%%
%%   <creator>
%%     <creatorName nameType="Personal">Jan Kowalski</creatorName>
%%     <givenName>Jan</givenName>
%%     <familyName>Kowalski</familyName>
%%     <nameIdentifier nameIdentifierScheme="ORCID" schemeURI="https://orcid.org">
%%       https://orcid.org/0000-0002-1825-0097
%%     </nameIdentifier>
%%     <nameIdentifier nameIdentifierScheme="ISNI">0000000121032683</nameIdentifier>
%%     <affiliation>AGH University of Krakow</affiliation>
%%   </creator>
-record(imo_agent, {
    name :: binary(),
    name_type = undefined :: undefined | binary(),
    family_name = undefined :: undefined | binary(),
    given_name = undefined :: undefined | binary(),
    %% DataCite contributorType: e.g. "Editor", "DataCollector", "ContactPerson"
    contributor_type = undefined :: undefined | binary(),
    identifiers = [] :: [#imo_agent_identifier{}],
    affiliations = [] :: [#imo_affiliation{}],
    %% EDM: agent as URI reference (rdf:resource on dc:creator etc.)
    uri = undefined :: undefined | binary()
}).

-record(imo_date, {
    value :: binary(),
    date_type = undefined :: undefined | binary()
}).

-record(imo_description, {
    value :: binary(),
    description_type = undefined :: undefined | binary(),
    lang = undefined :: undefined | binary()
}).

-record(imo_rights, {
    text = undefined :: undefined | binary(),
    uri = undefined :: undefined | binary(),
    lang = undefined :: undefined | binary()
}).

-record(imo_resource_type, {
    value = undefined :: undefined | binary(),
    general = undefined :: undefined | binary(),
    uri = undefined :: undefined | binary()
}).



%% Subject keyword with full DataCite 4.4 attributes.
%%
%%   <subject subjectScheme="LCSH"
%%            schemeURI="http://id.loc.gov/authorities/subjects"
%%            valueURI="http://id.loc.gov/authorities/subjects/sh85026371"
%%            classificationCode="QA76.9.A25"
%%            xml:lang="en">
%%     Computer security
%%   </subject>
-record(imo_subject, {
    value :: binary(),
    lang = undefined :: undefined | binary(),
    scheme = undefined :: undefined | binary(),
    scheme_uri = undefined :: undefined | binary(),
    value_uri = undefined :: undefined | binary()
}).


%% Related resource (relatedIdentifier in DataCite/OpenAIRE, dc:relation in DC/EDM).
%%
%% DataCite / OpenAIRE:
%%   <relatedIdentifier relatedIdentifierType="DOI" relationType="IsReferencedBy">
%%     10.5281/zenodo.1234567
%%   </relatedIdentifier>
%%
%% DC / EDM:
%%   <dc:relation rdf:resource="https://example.org/cho/2"/>
-record(imo_related_resource, {
    value :: binary(),
    identifier_type = undefined :: undefined | binary(),
    relation_type = undefined :: undefined | binary()
}).


%%%===================================================================
%%% DataCite-specific structured sub-records
%%%===================================================================

%% DataCite <geoLocation>: place name, point, bounding box, polygon.
-record(imo_geo_location, {
    place = undefined :: undefined | binary(),
    %% {Latitude, Longitude}
    point = undefined :: undefined | {float(), float()},
    %% {WestLon, EastLon, SouthLat, NorthLat}
    box = undefined :: undefined | {float(), float(), float(), float()},
    %% List of {Latitude, Longitude} vertices
    polygon = [] :: [{float(), float()}]
}).

%% DataCite <fundingReference>
-record(imo_funding_reference, {
    funder_name :: binary(),
    funder_identifier = undefined :: undefined | binary(),
    funder_identifier_type = undefined :: undefined | binary(),
    funder_scheme_uri = undefined :: undefined | binary(),
    award_number = undefined :: undefined | binary(),
    award_uri = undefined :: undefined | binary(),
    award_title = undefined :: undefined | binary()
}).




%%%===================================================================
%%% Representation (EDM WebResource / distribution)
%%%===================================================================

%% A digital representation of the described resource.
%%
%% In EDM each <edm:WebResource> describes a specific digital file
%% (e.g. a 3D scan, a thumbnail) with its own format, description,
%% and rights - distinct from the Cultural Heritage Object (CHO).
%%
%% For non-EDM schemas this record wraps content URLs with associated
%% per-file metadata (format, description) when available.
-record(imo_digital_representation, {
    %% RDF node identifier of the WebResource (rdf:about), or undefined
    id = undefined :: undefined | binary(),
    %% Downloadable URL (from edm:isShownBy or oaire:file)
    uri = undefined :: undefined | binary(),
    %% Schema.org target type:
    %%   web_page      -> subjectOf WebPage        (EDM isShownAt)
    %%   media_object  -> encoding MediaObject      (EDM isShownBy / WebResource)
    %%   data_download -> distribution DataDownload (OpenAIRE oaire:file)
    relation = undefined :: undefined | web_page | media_object | data_download,
    %% Per-representation formats (dc:type inside WebResource, MIME types)
    formats = [] :: [#imo_term{}],
    %% Per-representation descriptions (dc:description inside WebResource)
    descriptions = [] :: [#imo_description{}],
    %% Per-representation rights (edm:rights inside WebResource)
    rights = [] :: [#imo_rights{}],
    %% Per-representation creators (dc:creator inside WebResource - e.g. 3D model author)
    creators = [] :: [#imo_agent{}],
    %% Per-representation identifiers (dc:identifier inside WebResource - internal IDs)
    identifiers = [] :: [#imo_identifier{}],
    %% Digitisation/creation date of the digital representation (dcterms:created)
    created = undefined :: undefined | binary(),
    %% File size / extent of the digital representation (dcterms:extent)
    extent = undefined :: undefined | binary(),
    %% Source object URL - dcterms:isFormatOf (link to raw data)
    is_format_of = [] :: [binary()],
    %% Paradata / documentation URL - dcterms:isReferencedBy
    is_referenced_by = [] :: [binary()]
}).


%%%===================================================================
%%% Main record
%%%===================================================================

-record(imo_record, {
    source_schema :: dc | datacite | openaire | edm,

    %% dc:       <dc:identifier>
    %% datacite: <identifier identifierType="...">, <alternateIdentifier alternateIdentifierType="...">
    %% openaire: <datacite:identifier identifierType="...">, <datacite:alternateIdentifier ...>
    %% edm:      <dc:identifier> inside ProvidedCHO
    identifiers = [] :: [#imo_identifier{}],

    %% dc:       <dc:title>
    %% datacite: <titles> -> <title titleType="...">
    %% openaire: <datacite:titles> -> <datacite:title>
    %% edm:      <dc:title xml:lang="..."> inside <edm:ProvidedCHO>
    titles = [] :: [#imo_title{}],


    %% dc:       <dc:creator>
    %% datacite: <creators> -> <creator> (structured agent)
    %% openaire: <datacite:creators> -> <datacite:creator>
    %% edm:      <dc:creator> inside <edm:ProvidedCHO>
    creators = [] :: [#imo_agent{}],

    %% dc:       <dc:contributor>
    %% datacite: <contributors> -> <contributor contributorType="...">
    %% openaire: <datacite:contributors> -> <datacite:contributor>
    %% edm:      <dc:contributor> inside <edm:ProvidedCHO>
    contributors = [] :: [#imo_agent{}],

    %% dc:       <dc:publisher>
    %% datacite: <publisher>
    %% openaire: <datacite:publisher>
    %% edm:      <dc:publisher> inside <edm:ProvidedCHO>,
    %%           <edm:dataProvider>, <edm:provider> inside <ore:Aggregation>
    publishers = [] :: [#imo_agent{}],

    %% datacite/openaire: <publicationYear>
    publication_year = undefined :: undefined | binary(),

    %% dc:       <dc:date>
    %% datacite: <dates> -> <date dateType="...">
    %% openaire: <datacite:dates> -> <datacite:date dateType="...">
    %% edm:      <dc:date>, <dcterms:created>, <dcterms:issued>
    dates = [] :: [#imo_date{}],

    %% dc:       <dc:subject>
    %% datacite: <subjects> -> <subject subjectScheme="..." classificationCode="...">
    %% openaire: <datacite:subject subjectScheme="..." valueURI="...">
    %% edm:      <dc:subject> inside <edm:ProvidedCHO>
    subjects = [] :: [#imo_subject{}],

    %% dc:       <dc:description>
    %% datacite: <descriptions> -> <description descriptionType="..." xml:lang="...">
    %% openaire: <datacite:description descriptionType="...">
    %% edm:      <dc:description> inside <edm:ProvidedCHO>
    %%           (WebResource descriptions go to digital_representations)
    descriptions = [] :: [#imo_description{}],

    %% dc:       <dc:type>
    %% datacite: <resourceType resourceTypeGeneral="...">
    %% openaire: <oaire:resourceType resourceTypeGeneral="..." uri="...">
    %% edm:      <dc:type>, <edm:type> inside <edm:ProvidedCHO>
    resource_types = [] :: [#imo_resource_type{}],

    %% dc:       <dc:format>
    %% datacite: <formats> -> <format>
    %% openaire: <datacite:formats> -> <datacite:format>
    %% edm:      <dc:format> inside <edm:ProvidedCHO>
    %%           (WebResource dc:type -> digital_representations.formats)
    formats = [] :: [#imo_term{}],

    %% edm: <dcterms:medium> inside <edm:ProvidedCHO> - material of the CHO
    medium = [] :: [#imo_term{}],

    %% edm: <dcterms:extent> inside <edm:ProvidedCHO> - physical dimensions of the CHO
    extent = [] :: [binary()],

    %% dc/openaire/edm: <dc:language>, possibly with rdf:resource
    %% datacite: <language>
    languages = [] :: [#imo_term{}],

    %% dc:       <dc:rights>
    %% datacite: <rightsList> -> <rights rightsURI="..." xml:lang="...">
    %% openaire: <datacite:rights rightsURI="...">
    %% edm:      <dc:rights> inside <edm:ProvidedCHO>
    %%           (WebResource/Aggregation edm:rights -> digital_representations.rights)
    rights = [] :: [#imo_rights{}],

    %% dc: <dc:source>
    sources = [] :: [#imo_term{}],

    %% dc:       <dc:relation>
    %% datacite: <relatedIdentifiers> -> <relatedIdentifier ...>
    %% openaire: <datacite:relatedIdentifier ...>
    %% edm:      <dc:relation> inside <edm:ProvidedCHO>
    relations = [] :: [#imo_related_resource{}],

    %% dc: <dc:coverage>
    coverage = [] :: [#imo_term{}],

    %% edm: <dcterms:spatial> inside <edm:ProvidedCHO>
    spatial = [] :: [#imo_term{}],

    %% edm: <dcterms:temporal> inside <edm:ProvidedCHO>
    temporal = [] :: [#imo_term{}],

    %% DataCite: <sizes> -> <size>
    sizes = [] :: [binary()],

    %% DataCite: <geoLocations> -> <geoLocation>
    geo_locations = [] :: [#imo_geo_location{}],

    %% DataCite: <fundingReferences> -> <fundingReference>
    funding_references = [] :: [#imo_funding_reference{}],

    %% Digital digital_representations of the described resource.
    %% In EDM: each edm:WebResource + links from ore:Aggregation.
    %% In OpenAIRE: oaire:file entries.
    digital_representations = [] :: [#imo_digital_representation{}]
}).

-type imo_record() :: #imo_record{}.

-endif.
