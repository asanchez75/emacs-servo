/* Copyright (C) 2026 Adam Sanchez
   SPDX-License-Identifier: GPL-3.0-or-later */
/* Servo's WebDriver server listens on 0.0.0.0 with no option to change it.
   Preloaded into servoshell only, this turns every wildcard TCP listen
   address into loopback, so other machines cannot control the browser. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>
int bind(int fd, const struct sockaddr *a, socklen_t n) {
  static int (*real)(int, const struct sockaddr *, socklen_t);
  if (!real) real = dlsym(RTLD_NEXT, "bind");
  int type = 0; socklen_t tl = sizeof type;
  getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &tl);
  if (a && type == SOCK_STREAM) {
    if (a->sa_family == AF_INET && n >= sizeof(struct sockaddr_in)) {
      struct sockaddr_in s; memcpy(&s, a, sizeof s);
      if (s.sin_addr.s_addr == htonl(INADDR_ANY)) {
        s.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        return real(fd, (struct sockaddr *)&s, sizeof s);
      }
    } else if (a->sa_family == AF_INET6 && n >= sizeof(struct sockaddr_in6)) {
      struct sockaddr_in6 s; memcpy(&s, a, sizeof s);
      if (IN6_IS_ADDR_UNSPECIFIED(&s.sin6_addr)) {
        s.sin6_addr = in6addr_loopback;
        return real(fd, (struct sockaddr *)&s, sizeof s);
      }
    }
  }
  return real(fd, a, n);
}
