#ifndef SSHMON_MOBILE_CORE_H
#define SSHMON_MOBILE_CORE_H

#include <stdint.h>
#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

char* SMMobile_Init(const char* stateDir);
char* SMMobile_MeshCall(const char* reqJSON);
void SMMobile_FreeString(char* ptr);
int32_t SMConn_Connect(void);

#ifdef __cplusplus
}
#endif

#endif /* SSHMON_MOBILE_CORE_H */
