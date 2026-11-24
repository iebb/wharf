#ifndef WharfBridge_h
#define WharfBridge_h

// JSON in, JSON out. The caller frees the result with WharfFree.
// The request may contain secrets; neither side logs it.
char *WharfCall(const char *request);
void WharfFree(char *value);

#endif
