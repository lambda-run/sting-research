#include <openssl/ssl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static long rss(void){ FILE*f=fopen("/proc/self/status","r"); char b[256]; long k=0;
  while(fgets(b,sizeof b,f)) if(!strncmp(b,"VmRSS:",6)) sscanf(b+6,"%ld",&k); fclose(f); return k; }
int main(int argc,char**argv){
  int n = argc>1?atoi(argv[1]):1000;
  long base_start = rss();
  SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
  long base = rss();
  SSL **s = calloc(n,sizeof *s);
  BIO **rb = calloc(n,sizeof *rb), **wb = calloc(n,sizeof *wb);
  for(int i=0;i<n;i++){
    s[i]=SSL_new(ctx);
    rb[i]=BIO_new(BIO_s_mem()); wb[i]=BIO_new(BIO_s_mem());
    SSL_set_bio(s[i],rb[i],wb[i]);
    SSL_set_connect_state(s[i]);
    SSL_do_handshake(s[i]);       /* drives ClientHello into wb: allocates buffers */
  }
  long after = rss();
  printf("libssl load+CTX      %6ld KB\n", base-base_start);
  printf("%d SSL objs (CH sent) %6ld KB  -> %.1f KB/conn\n", n, after-base, (double)(after-base)/n);
  return 0;
}
