-- Graph node and edge titles and descriptions are previews and path names: required, under 200 characters.
-- New writes are validated in the worker; this brings existing rows in line. Idempotent.
UPDATE graph_nodes SET description=substr(trim(body),1,199) WHERE trim(description)='' AND trim(body)!='';
UPDATE graph_nodes SET description=substr(trim(title),1,199) WHERE trim(description)='';
UPDATE graph_nodes SET description=substr(description,1,198)||'…' WHERE length(description)>199;
UPDATE graph_nodes SET title=substr(title,1,198)||'…' WHERE length(title)>199;
UPDATE graph_edges SET description=substr(trim(body),1,199) WHERE trim(description)='' AND trim(body)!='';
UPDATE graph_edges SET description=substr(trim(title),1,199) WHERE trim(description)='';
UPDATE graph_edges SET description=substr(description,1,198)||'…' WHERE length(description)>199;
UPDATE graph_edges SET title=substr(title,1,198)||'…' WHERE length(title)>199;
UPDATE graphs SET description=substr(trim(title),1,199) WHERE trim(description)='';
UPDATE graphs SET description=substr(description,1,198)||'…' WHERE length(description)>199;
UPDATE graphs SET title=substr(title,1,198)||'…' WHERE length(title)>199;
