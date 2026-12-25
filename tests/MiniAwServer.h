// Minimal loopback HTTP server for tests and the in-app probe. Records every
// request; a handler decides the status code and body. Not for production use.
#pragma once
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <atomic>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

struct MiniRequest {
    std::string method, path, body;
};

class MiniAwServer {
public:
    // handler returns the HTTP status; fills respBody (default "{}").
    using Handler = std::function<int(const MiniRequest &, std::string &respBody)>;

    bool start(int port, Handler handler) {
        _handler = handler ? handler : [](const MiniRequest &, std::string &) { return 200; };
        _fd = ::socket(AF_INET, SOCK_STREAM, 0);
        if (_fd < 0) return false;
        int yes = 1;
        setsockopt(_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_port = htons((uint16_t)port);
        addr.sin_addr.s_addr = inet_addr("127.0.0.1");
        if (bind(_fd, (sockaddr *)&addr, sizeof(addr)) != 0 || listen(_fd, 16) != 0) {
            ::close(_fd);
            _fd = -1;
            return false;
        }
        _running = true;
        _thread = std::thread([this] { run(); });
        return true;
    }

    void stop() {
        if (!_running) return;
        _running = false;
        ::shutdown(_fd, SHUT_RDWR);
        ::close(_fd);
        if (_thread.joinable()) _thread.join();
        _fd = -1;
    }

    ~MiniAwServer() { stop(); }

    std::vector<MiniRequest> requests() {
        std::lock_guard<std::mutex> lock(_gate);
        return _log;
    }

    size_t requestCount() {
        std::lock_guard<std::mutex> lock(_gate);
        return _log.size();
    }

private:
    void run() {
        while (_running) {
            int client = ::accept(_fd, nullptr, nullptr);
            if (client < 0) break;
            handleClient(client);
            ::close(client);
        }
    }

    void handleClient(int client) {
        std::string raw;
        char buf[4096];
        // Read until headers complete, then until Content-Length satisfied.
        size_t headerEnd = std::string::npos;
        long contentLength = 0;
        for (;;) {
            ssize_t n = ::recv(client, buf, sizeof(buf), 0);
            if (n <= 0) return;
            raw.append(buf, (size_t)n);
            if (headerEnd == std::string::npos) {
                headerEnd = raw.find("\r\n\r\n");
                if (headerEnd == std::string::npos) continue;
                std::string headers = raw.substr(0, headerEnd);
                size_t cl = headers.find("Content-Length:");
                if (cl == std::string::npos) cl = headers.find("content-length:");
                if (cl != std::string::npos)
                    contentLength = strtol(headers.c_str() + cl + 15, nullptr, 10);
            }
            if (headerEnd != std::string::npos &&
                raw.size() >= headerEnd + 4 + (size_t)contentLength)
                break;
        }
        MiniRequest req;
        size_t sp1 = raw.find(' ');
        size_t sp2 = raw.find(' ', sp1 + 1);
        if (sp1 == std::string::npos || sp2 == std::string::npos) return;
        req.method = raw.substr(0, sp1);
        req.path = raw.substr(sp1 + 1, sp2 - sp1 - 1);
        req.body = raw.substr(headerEnd + 4, (size_t)contentLength);
        std::string respBody = "{}";
        int status;
        {
            std::lock_guard<std::mutex> lock(_gate);
            _log.push_back(req);
        }
        status = _handler(req, respBody);
        const char *reason = status == 200 ? "OK"
            : status == 304 ? "Not Modified"
            : status == 404 ? "Not Found" : "Error";
        std::string resp = "HTTP/1.1 " + std::to_string(status) + " " + reason + "\r\n";
        if (status == 304) {
            resp += "Connection: close\r\n\r\n"; // 304 carries no body
        } else {
            resp += "Content-Type: application/json\r\nContent-Length: " +
                    std::to_string(respBody.size()) + "\r\nConnection: close\r\n\r\n" + respBody;
        }
        ::send(client, resp.c_str(), resp.size(), 0);
    }

    int _fd = -1;
    std::atomic<bool> _running{false};
    std::thread _thread;
    std::mutex _gate;
    std::vector<MiniRequest> _log;
    Handler _handler;
};
