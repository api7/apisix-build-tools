/*
 * C shim of the contract module. It is compiled into the same .so as the
 * Rust code, using only the headers of apisix-runtime-dev: nginx (T0), the
 * generated ABI fingerprint, LuaJIT, and lua-nginx-module's public API (T1).
 */

#include <ngx_config.h>
#include <ngx_core.h>
#include <ngx_http.h>
#include <ngx_http_lua_api.h>
#include <lauxlib.h>


static int
apisix_contract_loader(lua_State *L)
{
    lua_createtable(L, 0, 2);

    lua_pushliteral(L, NGX_APISIX_ABI);
    lua_setfield(L, -2, "abi");

    lua_pushinteger(L, ngx_http_lua_version);
    lua_setfield(L, -2, "ngx_http_lua_version");

    return 1;
}


/* Make require("apisix_contract") available to Lua through the T1 API. */
ngx_int_t
apisix_contract_register_preload(ngx_conf_t *cf)
{
    return ngx_http_lua_add_package_preload(cf, "apisix_contract",
                                            apisix_contract_loader);
}
