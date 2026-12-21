#include <napi/native_api.h>

// Some N-API runtimes return the backing buffer base for DataView data.
static napi_status baseDataViewInfo(napi_env env, napi_value value, size_t *length, void **data,
                                    napi_value *backing, size_t *offset) {
    napi_status status = napi_get_dataview_info(env, value, length, data, backing, offset);
    if (status == napi_ok && data && *data && offset)
        *data = static_cast<unsigned char *>(*data) - *offset;
    return status;
}

#define napi_get_dataview_info baseDataViewInfo
#include "../../sdk/harmony/src/main/cpp/jsbay_harmony.cpp"
