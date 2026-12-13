# jq's * replaces arrays, which drops the permission entries that only this machine has
def expand_home: if startswith("~/") then $home + ltrimstr("~") else . end;
.[0] as $local
| (.[1] | if .permissions.additionalDirectories then .permissions.additionalDirectories |= map(expand_home) else . end) as $shared
| reduce ("allow", "ask", "deny", "additionalDirectories") as $key
    ($local * $shared;
     if ($local.permissions[$key] or $shared.permissions[$key]) then
       .permissions[$key] = (($local.permissions[$key] // []) + ($shared.permissions[$key] // []) | unique)
     else
       .
     end)
