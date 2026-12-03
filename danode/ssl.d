/** danode/ssl.d - SSL context management: certificate loading, SNI, TLS configuration
  * License: GPLv3 (https://github.com/DannyArends/DaNode) - Danny Arends **/
module danode.ssl;

version(SSL) {
  import danode.imports;
  import danode.includes;

  import danode.filesystem : isFILE, isDIR;
  import danode.log : log, tag, error, Level;

  // SSL context structure, stored relation between hostname 
  // and the SSL context, should be allocated only once available to C, and deallocated at exit
  struct SSLcontext {
    char[256]   hostname;
    SSL_CTX*    context;
  }

  alias size_t VERSION;
  immutable VERSION SSL23 = 0, SSL3 = 1, TLS1 = 2, DTLS1 = 3;
  immutable int EVP_PKEY_RSA = 6;
  immutable int EVP_PKEY_OP_KEYGEN = 8;
  immutable int EVP_PKEY_CTRL_RSA_KEYGEN_BITS = 1;

  alias ExternC(T) = SetFunctionAttributes!(T, "C", functionAttributes!T);

  extern (C)
  {
    __gshared SSLcontext[] contexts;         // SSL / HTTPs contexts (allocated globally from C)
    private __gshared Mutex ctxMutex;
    private Mutex contextsMutex() { return initOnce!ctxMutex(new Mutex()); }

    // C callback function to switch SSL contexts after hostname lookup
    static void switchContext(SSL* ssl, int *ad, void *arg) {
      string hostname = to!(string)(cast(const(char*)) SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name));
      log(Level.Verbose, "SSL: [I] Looking for hostname: %s", hostname);
      if(hostname is null) { log(Level.Verbose, "SSL: [W] Client no SNI support, using default: contexts[0]"); return; }
      synchronized(contextsMutex()) {
        ptrdiff_t idx = findContext(hostname);
        if (idx >= 0) { 
          log(Level.Verbose, "SSL: [I] Switching SSL context to %s", hostname); 
          SSL_set_SSL_CTX(ssl, contexts[idx].context);
        }else{ error("SSL: Callback failed to find certificate for %s", hostname); }
      }
    }
  }

  void generateKey(string path, int bits = 4096) {
    if (path.exists()) return;
    log(Level.Always, "SSL: Generating %d-bit RSA key at %s", bits, path);
    EVP_PKEY_CTX* ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, null);
    scope(exit) EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_keygen_init(ctx);
    EVP_PKEY_CTX_ctrl(ctx, EVP_PKEY_RSA, EVP_PKEY_OP_KEYGEN, EVP_PKEY_CTRL_RSA_KEYGEN_BITS, bits, null);
    EVP_PKEY* pkey;
    if (EVP_PKEY_keygen(ctx, &pkey) <= 0) { error("SSL: Keygen failed for %s", path); return; }
    scope(exit) EVP_PKEY_free(pkey);
    BIO* bio = BIO_new_file(toStringz(path), "w");
    scope(exit) BIO_free(bio);
    PEM_write_bio_PrivateKey(bio, pkey, null, null, 0, null, null);
  }

  @nogc ptrdiff_t findContext(string hostname) nothrow {
    for (size_t x = 0; x < contexts.length; x++) {
      if (hostname.endsWith(fromStringz(contexts[x].hostname))) return(x);
    }
    return(-1);
  }

  // Create a new SSL context pointer using a certificate, chain and privateKey file
  SSL_CTX* createCTX(string chainFile, string keyFile) {
    SSL_CTX* ctx = SSL_CTX_new(TLS_server_method());
    sslAssert(!(ctx is null));

    SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
    SSL_CTX_set_cipher_list(ctx, "ECDHE-RSA-AES256-GCM-SHA384:ECDHE-RSA-CHACHA20-POLY1305");
    SSL_CTX_set_ciphersuites(ctx, "TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256");
    SSL_CTX_set_options(ctx, 0x00400000U); //SSL_OP_CIPHER_SERVER_PREFERENCE
    sslAssert(SSL_CTX_set1_groups_list(ctx, "X25519MLKEM768:X25519:P-256:P-384") > 0);

    if (isFILE(chainFile)) {
      log(Level.Verbose, "SSL: [I] Loading certificate+chain from file: %s", chainFile);
      sslAssert(SSL_CTX_use_certificate_chain_file(ctx, cast(const char*) toStringz(chainFile)) > 0);
    } else {
      log(Level.Verbose, "SSL: [W] No chain file for %s", chainFile);
      return(null);
    }
    sslAssert(SSL_CTX_use_PrivateKey_file(ctx, cast(const char*) toStringz(keyFile), 1) > 0);
    sslAssert(SSL_CTX_check_private_key(ctx) > 0);
    return ctx;
  }

  // Does the hostname requested have a certificate ?
  bool hasCertificate(string hostname) {
    bool found;
    synchronized(contextsMutex()) { found = (findContext(hostname) >= 0); }
    log(Level.Trace, "SSL: [T] '%s' certificate? %s", hostname, found);
    return found;
  }

  // Should be used after all SSL class
  int checkForError(SSL* ssl, Socket socket, int retcode) {
    int err = SSL_get_error(ssl, retcode);
    switch (err) {
      case SSL_ERROR_NONE: break;
      case SSL_ERROR_SSL: break;
      case SSL_ERROR_ZERO_RETURN: break;
      case SSL_ERROR_WANT_READ: break;
      case SSL_ERROR_WANT_WRITE: break;
      case SSL_ERROR_WANT_CONNECT: break;
      case SSL_ERROR_WANT_ACCEPT: break;
      case SSL_ERROR_WANT_X509_LOOKUP: break;
      case SSL_ERROR_SYSCALL: break;
      default: error("SSL: SSL_get_error %s %d", err, retcode); break;
    }
    return(err);
  }

  // loads an SSL context for hostname from the .chain file at path;
  SSLcontext loadContext(string chainFile, string hostname, string keyFile) {
    SSLcontext ctx;
    for(size_t x = 0; x < hostname.length; x++) { ctx.hostname[x] = hostname[x]; }
    ctx.hostname[hostname.length] = '\0';
    ctx.context = createCTX(chainFile, keyFile);
    if (ctx.context is null) { error("SSL: Failed to create context for %s", hostname); return ctx; }
    log(Level.Verbose, "SSL: [I] Context created, certificate: %s", fromStringz(ctx.hostname));
    SSL_CTX_callback_ctrl(ctx.context,SSL_CTRL_SET_TLSEXT_SERVERNAME_CB, cast(ExternC!(void function())) &switchContext);
    return(ctx);
  }

  // Reload all SSL contexts from sslPath without restarting the server
  void loadSSL(string sslPath = ".ssl/", string sslKey = ".ssl/server.key") {
    log(Level.Verbose, "SSL: [I] loading sslPath: %s, sslKey: %s", sslPath, sslKey);
    if (!isDIR(sslPath)) { error("SSL: sslPath '%s' not found", sslPath); return; }
    if (!isFILE(sslKey)) { sslKey.generateKey(); }

    SSLcontext[] localContexts;
    foreach (DirEntry d; dirEntries(sslPath, SpanMode.shallow)) {
      if (d.name.endsWith(".chain")) {
        string hostname = baseName(d.name, ".chain");
        if (hostname.length < 254) {
          log(Level.Verbose, "SSL: [I] Reloading certificate at: '%s'", d.name);
          auto lc = loadContext(d.name, hostname, sslKey);
          if (lc.context !is null) localContexts ~= lc;
        }
      }
    }
    synchronized(contextsMutex()) { contexts = localContexts; }
    log(Level.Always, "SSL: [I] Loaded %s SSL certificates", contexts.length);
  }

  // Close the server SSL socket, and clean up the different contexts
  void closeSSL(Socket socket) {
    log(Level.Verbose, "SSL: [I] Closing server SSL socket");
    socket.close();
    log(Level.Verbose, "SSL: [I] Cleaning up %d SSL contexts", contexts.length);
    synchronized(contextsMutex()) {
      foreach (ref ctx; contexts) { SSL_CTX_free(ctx.context); }
      contexts = null;
    }
  }

  void sslAssert(bool ret) { if (!ret) { ERR_print_errors_fp(null); throw new Exception("SSL_ERROR"); } }

  unittest {
    tag(Level.Always, "FILE", "%s", __FILE__);

    // SNI context matching - no handshake, context pointer left null (findContext reads only hostname)
    auto saved = contexts;
    scope(exit) contexts = saved;
    static SSLcontext mk(string h) { SSLcontext c; c.hostname[0 .. h.length] = h[]; c.hostname[h.length] = '\0'; return c; }
    contexts = [mk("example.com"), mk("test.org")];

    assert(findContext("example.com") == 0, "exact host must match its context");
    assert(findContext("test.org") == 1, "second exact host must match");
    assert(findContext("absent.net") == -1, "unknown host must return -1");
    assert(hasCertificate("example.com"), "hasCertificate must see a loaded host");
    assert(!hasCertificate("absent.net"), "hasCertificate must reject unknown host");
    // Documents current behaviour: matching is endsWith(), so a look-alike also matches (no label boundary)
    assert(findContext("notexample.com") == 0, "suffix match currently accepts look-alike host");

    // generateKey - exercises libcrypto EVP RSA keygen + PEM write
    string kpath = buildPath(tempDir, "danode_test_ssl.key");
    if (kpath.exists) remove(kpath);
    generateKey(kpath, 2048);
    assert(kpath.exists, "generateKey must write a key file");
    assert(getSize(kpath) > 0, "generated key must be non-empty");
    remove(kpath);
  }
}
