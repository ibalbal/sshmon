#ifndef SSHMON_MOBILE_CORE_H
#define SSHMON_MOBILE_CORE_H

#include <stdint.h>
#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

char* SMMobile_Init(const char* stateDir);
char* SMMobile_MeshCall(const char* reqJSON);
int32_t SMMobile_RespondPrompt(const char* promptID, int32_t approved);

int64_t SMMobile_StartCollector(const char* reqJSON);
char* SMMobile_PollCollector(int64_t handle, int32_t timeoutMs);
int32_t SMMobile_SetCollectorDetail(int64_t handle, int32_t detailActive);
void SMMobile_StopCollector(int64_t handle);

char* SMMobile_ExecScript(const char* reqJSON);
int32_t SMMobile_OpenSFTPFD(const char* reqJSON, char** outErrJSON);

int64_t SMMobile_OpenTerminal(const char* reqJSON);
int32_t SMMobile_ReadTerminal(int64_t handle, int32_t timeoutMs, uint8_t** outBytes, int32_t* outLen, char** outMetaJSON);
int32_t SMMobile_WriteTerminal(int64_t handle, const uint8_t* data, int32_t length);
int32_t SMMobile_ResizeTerminal(int64_t handle, int32_t cols, int32_t rows);
void SMMobile_CloseTerminal(int64_t handle);

void SMMobile_FreeString(char* ptr);
void SMMobile_FreeBytes(void* ptr);

#ifdef __cplusplus
}
#endif

#endif /* SSHMON_MOBILE_CORE_H */
