CREATE DATABASE IF NOT EXISTS quick_token DEFAULT CHARACTER SET utf8mb4;
USE quick_token;

-- 账户额度表（version 用于乐观锁防并发更新冲突）
CREATE TABLE IF NOT EXISTS token_account (
    id         BIGINT AUTO_INCREMENT PRIMARY KEY,
    user_id    BIGINT         NOT NULL,
    api_key    VARCHAR(64)    NOT NULL,
    balance    DECIMAL(18, 6) NOT NULL DEFAULT 0,
    version    INT            NOT NULL DEFAULT 0,
    status     TINYINT        NOT NULL DEFAULT 1 COMMENT '1=正常 0=禁用',
    updated_at DATETIME       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uk_api_key (api_key),
    KEY idx_user_id (user_id)
) ENGINE=InnoDB COMMENT='API Key 与账户余额表';

-- 多模型差异化计费规则表
CREATE TABLE IF NOT EXISTS model_pricing (
    id                       BIGINT AUTO_INCREMENT PRIMARY KEY,
    model                    VARCHAR(64)    NOT NULL,
    input_price_per_million  DECIMAL(12, 4) NOT NULL,
    output_price_per_million DECIMAL(12, 4) NOT NULL,
    updated_at               DATETIME       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uk_model (model)
) ENGINE=InnoDB COMMENT='模型差异化计费规则表';

-- 调用账单流水表（uk_event_id 保证 RocketMQ 重复消费幂等；idx_bill_query 支持覆盖索引 + 延迟关联深分页）
CREATE TABLE IF NOT EXISTS token_bill (
    id                BIGINT AUTO_INCREMENT PRIMARY KEY,
    event_id          VARCHAR(64)    NOT NULL COMMENT '幂等事件 ID',
    user_id           BIGINT         NOT NULL,
    api_key           VARCHAR(64)    NOT NULL,
    model             VARCHAR(64)    NOT NULL,
    prompt_tokens     INT            NOT NULL,
    completion_tokens INT            NOT NULL,
    cost              DECIMAL(18, 6) NOT NULL,
    created_at        DATETIME       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uk_event_id (event_id),
    KEY idx_bill_query (user_id, model, created_at, id)
) ENGINE=InnoDB COMMENT='Token 消耗账单流水表';

-- 初始化示例计费规则
INSERT IGNORE INTO model_pricing (model, input_price_per_million, output_price_per_million) VALUES
('deepseek-ai/DeepSeek-V3.2', 2.0000, 3.0000),
('BAAI/bge-m3',               0.1000, 0.0000);
